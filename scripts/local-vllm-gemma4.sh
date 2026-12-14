#!/usr/bin/env bash
#
# local-vllm-gemma4.sh — launch a local vLLM OpenAI server serving
# google/gemma-4-26B-a4b-it (MoE, A4B active) on a single NVIDIA GPU.
#
# Targets Burin Code's `providers.local` entry, which already points at
# http://localhost:8000/v1/chat/completions, so no Burin config changes
# are required. Pair with:
#
#   export LOCAL_LLM_BASE_URL=http://localhost:8000
#   export BURIN_EVAL_MODEL=local-gemma4-26b
#
# Usage:
#   scripts/local-vllm-gemma4.sh [start|stop|status|logs|restart]
#
# Optional LoRA adapter:
#   ADAPTER=artifacts/lora/gemma4-e4b-burin-toolcall LORA_NAME=burin \
#     scripts/local-vllm-gemma4.sh start
#   export LOCAL_LLM_MODEL=burin
#
# Expects HUGGINGFACE_API_KEY or HF_TOKEN in ~/.env or the current
# environment. Gemma 4 is gated on Hugging Face — accept the license at
# https://huggingface.co/google/gemma-4-26B-a4b-it once before running.
#
set -euo pipefail

CONTAINER_NAME="burin-gemma4"
# vLLM's `:latest` didn't ship Gemma 4 model support yet; `gemma4-cu130`
# is the dedicated Gemma 4 image published on 2026-04-10 targeting CUDA
# 13.x (matches WSL2's nvidia driver). Bumping the tag when a later
# release lands is the only change needed here.
IMAGE="vllm/vllm-openai:gemma4-cu130"
#
# Variant selection — override with VARIANT=26b|31b|e4b|e2b env var.
# e4b (4B dense) is the default for iteration / smoke tests because
# it downloads in <2 min and warms up in another ~2 min on a 5090.
# 26b (MoE, A4B active) is the production-quality variant for the
# final eval and LoRA training; flip to it once you're ready to wait
# ~30 min for the initial HF download.
VARIANT="${VARIANT:-e4b}"
case "$VARIANT" in
    e2b)     MODEL_ID="google/gemma-4-e2b-it"                  ; SERVED_NAME="gemma-4-e2b-it" ;;
    e4b)     MODEL_ID="google/gemma-4-e4b-it"                  ; SERVED_NAME="gemma-4-e4b-it" ;;
    26b)     MODEL_ID="google/gemma-4-26B-a4b-it"              ; SERVED_NAME="gemma-4-26b-a4b-it" ;;
    # Pre-quantized FP8 — vLLM-ready, no bf16->fp8 mmap blowup.
    # The bf16->fp8 path needs ~100 GB host RAM to mmap two 50 GB shards;
    # this variant ships native FP8 weights (~26 GB) so it loads cleanly
    # on a 32 GB-capped WSL host with a 32 GB VRAM card. Note: vLLM's
    # FP8 MoE backend requires gate/up dims divisible by block_n=128,
    # which Gemma 4 26B (gate/up=704) violates — observed 2026-04-14.
    # Use 26b-nvfp4 instead on Blackwell GPUs (RTX 50-series).
    26b-fp8)   MODEL_ID="protoLabsAI/gemma-4-26B-A4B-it-FP8"          ; SERVED_NAME="gemma-4-26b-a4b-it-fp8" ;;
    # NVFP4 — native to Blackwell (RTX 50-series); avoids the FP8 MoE
    # block-divisibility issue and runs faster than FP8 on this hardware.
    26b-nvfp4) MODEL_ID="bg-digitalservices/Gemma-4-26B-A4B-it-NVFP4" ; SERVED_NAME="gemma-4-26b-a4b-it-nvfp4" ;;
    31b)     MODEL_ID="google/gemma-4-31B-it"                  ; SERVED_NAME="gemma-4-31b-it" ;;
    *)
        echo "error: unknown VARIANT '$VARIANT' (expected e2b, e4b, 26b, 26b-fp8, 26b-nvfp4, or 31b)" >&2
        exit 1
        ;;
esac
PORT="${PORT:-8000}"
MAX_MODEL_LEN="${MAX_MODEL_LEN:-131072}"
GPU_UTIL="${GPU_UTIL:-0.90}"
ADAPTER="${ADAPTER:-}"
LORA_NAME="${LORA_NAME:-burin}"
# Default to FP8 for 26b/31b on-the-fly (they otherwise overflow 32 GB
# VRAM), bf16 for the small e2b/e4b variants which fit natively, and
# *don't* re-quantize the 26b-fp8 variant — it already ships FP8.
if [[ -z "${QUANTIZATION:-}" ]]; then
    case "$VARIANT" in
        26b|31b)             QUANTIZATION="fp8" ;;
        26b-fp8|26b-nvfp4)   QUANTIZATION="" ;;
        *)                   QUANTIZATION="none" ;;
    esac
fi
LOAD_FORMAT="${LOAD_FORMAT:-auto}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

log() { printf '\n\033[1;36m>>> %s\033[0m\n' "$*"; }

# Resolve HF token from the shell, then fall back to .env in the repo root.
resolve_hf_token() {
    if [[ -n "${HF_TOKEN:-}" ]]; then
        echo "$HF_TOKEN"
        return
    fi
    if [[ -n "${HUGGINGFACE_API_KEY:-}" ]]; then
        echo "$HUGGINGFACE_API_KEY"
        return
    fi
    if [[ -f "$REPO_ROOT/.env" ]]; then
        local val
        val=$(awk -F= '/^HF_TOKEN=/{sub(/^HF_TOKEN=/, ""); print; exit}' "$REPO_ROOT/.env")
        if [[ -n "$val" ]]; then
            echo "$val"
            return
        fi
        val=$(awk -F= '/^HUGGINGFACE_API_KEY=/{sub(/^HUGGINGFACE_API_KEY=/, ""); print; exit}' "$REPO_ROOT/.env")
        if [[ -n "$val" ]]; then
            echo "$val"
            return
        fi
    fi
    echo ""
}

cmd_start() {
    local hf_token
    hf_token="$(resolve_hf_token)"
    if [[ -z "$hf_token" ]]; then
        echo "error: HF_TOKEN / HUGGINGFACE_API_KEY not set and no .env entry found" >&2
        echo "       Accept the Gemma 4 license at https://huggingface.co/${MODEL_ID}" >&2
        echo "       then export HF_TOKEN=hf_... or add it to $REPO_ROOT/.env" >&2
        exit 1
    fi

    if docker ps --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
        log "$CONTAINER_NAME already running"
        docker ps --filter "name=$CONTAINER_NAME"
        return
    fi
    if docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
        log "removing stopped container $CONTAINER_NAME"
        docker rm -f "$CONTAINER_NAME" >/dev/null
    fi

    mkdir -p "$HOME/.cache/huggingface"
    local adapter_mount_args=()
    local lora_args=()
    if [[ -n "$ADAPTER" ]]; then
        local adapter_host_path="$ADAPTER"
        if [[ "$adapter_host_path" != /* ]]; then
            adapter_host_path="$REPO_ROOT/$adapter_host_path"
        fi
        if [[ ! -d "$adapter_host_path" ]]; then
            echo "error: ADAPTER does not point to a directory: $adapter_host_path" >&2
            exit 1
        fi
        adapter_mount_args=(-v "$adapter_host_path:/opt/burin-lora-adapter:ro")
        lora_args=(--enable-lora --lora-modules "$LORA_NAME=/opt/burin-lora-adapter")
        log "mounting LoRA adapter $adapter_host_path as model $LORA_NAME"
    fi

    log "starting vLLM with $MODEL_ID ($QUANTIZATION, served as $SERVED_NAME)"
    local load_format_args=()
    if [[ "$LOAD_FORMAT" != "auto" ]]; then
        load_format_args=(--load-format "$LOAD_FORMAT")
    fi
    local quant_args=()
    if [[ -n "$QUANTIZATION" && "$QUANTIZATION" != "none" ]]; then
        quant_args=(--quantization "$QUANTIZATION")
    fi

    docker run -d \
        --name "$CONTAINER_NAME" \
        --gpus all \
        --ipc=host \
        --shm-size=8g \
        -p "$PORT:8000" \
        -v "$HOME/.cache/huggingface:/root/.cache/huggingface" \
        "${adapter_mount_args[@]}" \
        -e "HF_TOKEN=$hf_token" \
        -e "HUGGING_FACE_HUB_TOKEN=$hf_token" \
        "$IMAGE" \
        --model "$MODEL_ID" \
        --served-model-name "$SERVED_NAME" \
        "${quant_args[@]}" \
        "${load_format_args[@]}" \
        --dtype bfloat16 \
        --max-model-len "$MAX_MODEL_LEN" \
        --gpu-memory-utilization "$GPU_UTIL" \
        --enable-prefix-caching \
        "${lora_args[@]}" \
        --trust-remote-code \
        --api-key ""

    log "container started; follow logs with: $0 logs"
}

cmd_stop() {
    if docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
        log "stopping $CONTAINER_NAME"
        docker rm -f "$CONTAINER_NAME" >/dev/null
    else
        log "$CONTAINER_NAME not running"
    fi
}

cmd_status() {
    docker ps -a --filter "name=$CONTAINER_NAME"
    echo
    log "probing $PORT/v1/models"
    curl -s "http://localhost:$PORT/v1/models" || echo "(not reachable)"
    echo
}

cmd_logs() {
    docker logs -f "$CONTAINER_NAME"
}

cmd_restart() {
    cmd_stop
    cmd_start
}

cmd_wait_ready() {
    local timeout_s="${1:-600}"
    local elapsed=0
    log "waiting up to ${timeout_s}s for /v1/models"
    while [[ $elapsed -lt $timeout_s ]]; do
        if curl -fs "http://localhost:$PORT/v1/models" >/dev/null 2>&1; then
            log "ready"
            curl -s "http://localhost:$PORT/v1/models" | head -c 500
            echo
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    log "timeout waiting for readiness; last status:"
    docker logs --tail 40 "$CONTAINER_NAME" 2>&1 | tail -40
    return 1
}

case "${1:-start}" in
    start)   cmd_start ;;
    stop)    cmd_stop ;;
    status)  cmd_status ;;
    logs)    cmd_logs ;;
    restart) cmd_restart ;;
    wait)    cmd_wait_ready "${2:-600}" ;;
    *)
        echo "usage: $0 {start|stop|status|logs|restart|wait [seconds]}"
        exit 1
        ;;
esac
