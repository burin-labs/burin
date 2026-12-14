#!/usr/bin/env bash
#
# local-llama-qwen36.sh — run Unsloth's Qwen3.6-35B-A3B GGUF under
# `llama-server` on Apple Silicon (Metal) or any CPU+CUDA host.
#
# Pairs with Burin's `providers.llamacpp` entry (localhost:8001). On
# M5 Pro / 48 GB the Q4_K_XL variant is stable with the default
# 65 536-token context window, one server slot, q8_0 KV cache, and an 8 GiB
# prompt RAM cache.
#
# The prompt RAM cache is what keeps a single slot usable: with one slot, an
# interleaved classify/judge call evicts the agent loop's KV state, and
# `--cache-ram` plus the default-on `--cache-idle-slots` is what lets the agent
# conversation come back without re-prefilling it. Measured on this host, build
# b10360, over a 25 351-token agent-shaped conversation, per interleave+return
# cycle at steady state:
#
#   --cache-ram 8192 :     50 tokens reprocessed,    323 ms prefill
#   --cache-ram 0    : 25 397 tokens reprocessed, 52 268 ms prefill
#
# Prefill is processed in `--ubatch-size` chunks and llama.cpp's default is 512,
# which leaves prefill throughput on the table for this MoE. Agentic turns are
# prompt-heavy, so prefill is the dominant cost whenever the prompt cache misses.
# Measured on this host at llama.cpp v0.2.0 (build 10566), Q4_K_XL, q8_0 KV:
#
#   llama-bench pp8192, one process, r=2:
#     ub  512:  777.8 tok/s      ub 1024:  874.1 tok/s     ub 2048: 1064.9 tok/s
#   llama-server, ~7 500-token agent-shaped prompt, cold prefill, quiet host:
#     ub 2048:  933.3 tok/s, 8.04 s to first token
#
# ub 2048 is the optimum, worth +37% over the default 512 in the same process.
# Generation is unaffected — ubatch is a prefill parameter.
#
# Do not read the version history as a throughput win. Against the previous
# build (b10360 measured 508.6 / 544.4 / 593.9 tok/s on the same matrix) the
# quiet-host server ceiling did not move at all: 929.8 tok/s / 8.07 s then
# versus 933.3 / 8.04 s now. What v0.2.0 improved is how much of that ceiling
# survives machine load, where a load-fair comparison gives +42% at ub 2048.
# Numbers taken under lighter load than their control are not evidence of a
# win. The full tables and the load discipline they
# were measured under.
#
# KV must be UNIFORM. At ub 2048, q8_0/q8_0 measured 1077.3 tok/s prefill
# against f16/f16's 876.8, so the q8_0 default stands — though the reason has
# changed, since f16 now ties on generation and loses only on prefill, where at
# b10360 it lost on both axes. Mixing the two types falls off a cliff: q8_0 K
# with f16 V measured 182.9 tok/s and the reverse 69.4, a 5.9x and 15.5x
# collapse that presents as a generic slowdown rather than an error. KV_QUANT
# below drives both `--cache-type-k` and `--cache-type-v` from one variable
# precisely so that mixed pair is unreachable here; keep it that way if you
# ever split them.
#
# `--cache-reuse` is deliberately NOT passed. This model cannot use it. It is
# gated on `llama_memory_can_shift()`, which is false whenever the model's rope
# type is (interleaved) mrope: `qwen35moe` is IMROPE, so `n_pos_per_embd() == 4`
# and K-shift — which assumes one global position per token — is ill-defined.
# llama-server accepts `--cache-reuse N` on the command line and then silently
# zeroes it at load, logging "cache_reuse is not supported by this context, it
# will be disabled". This is a property of the model architecture, not of any
# flag: it is unaffected by `--kv-unified`, `--swa-full`, and the KV quant.
# Re-check this only if the route moves to a non-mrope model, where the flag
# does work and is worth having for history trimming: on a supporting model,
# deleting one middle turn cost 1 token of prefill with `--cache-reuse 256`
# versus 7 566 without. It only helps that shape — a contiguous block removed
# with the suffix verbatim — because the reuse scan advances only its cache
# cursor. Rewriting a turn in place measured identical with it on and off.
#
# llama.cpp splits `--ctx-size` across `--parallel` slots;
# Burin's catalog advertises a 65 536-token runtime context for this route, so
# the launcher refuses configs whose per-slot context is smaller than the
# advertised window. Raise MAX_CTX before raising PARALLEL_SLOTS. The KV cache
# defaults to q8_0 (not q4_0): q4_0 KV quantization
# visibly degrades coherence as the agent-loop context grows, surfacing as
# `<tool_call>` repetition-collapse and empty (completion_tokens=1) responses
# mid-run — a clean single-shot probe hides it because the damage only shows
# over a long multi-turn context. q8_0 fixed a failing py-smoke ladder with
# headroom to spare on 48 GB. Drop to q4_0 only if memory-starved, and re-run
# a full Burin ladder before trusting it.
#
# Usage:
#   scripts/local-llama-qwen36.sh [start|foreground|stop|status|logs|restart|wait]
#
# First-time setup:
#   brew install llama.cpp hf
#   hf download unsloth/Qwen3.6-35B-A3B-GGUF \
#       --include "Qwen3.6-35B-A3B-UD-Q4_K_XL.gguf" \
#       --local-dir ~/models/qwen3.6
#
# Environment overrides (all optional):
#   QWEN36_MODEL_PATH   path to the GGUF file
#   QWEN36_ALIAS        served-model name (matches providers.toml id)
#   QWEN36_PORT         bind port (default 8001 — keeps vLLM on 8000)
#   MAX_CTX             context tokens (default 65536)
#   KV_QUANT            KV cache quant: q8_0 | q4_0 | f16 (default q8_0;
#                       q4_0 degrades agent-loop coherence, see header)
#   N_GPU_LAYERS        Metal/CUDA offload (default 99 = all)
#   UBATCH              prefill batch tokens, sets both --batch-size and
#                       --ubatch-size (default 2048; llama.cpp's own default of
#                       512 costs ~37% prefill throughput here — see header)
#   PARALLEL_SLOTS      llama-server slots (default 1; --ctx-size is split
#                       across slots, so increase MAX_CTX before raising this)
#   ADVERTISED_CTX      Burin runtime_context_window for this route (default
#                       65536; guardrail only, must match the active catalog)
#   CACHE_RAM_MB        prompt cache RAM MiB (default 8192; 0 disables the
#                       prompt cache, which also disables --cache-idle-slots
#                       and so forces a full re-prefill of the agent
#                       conversation after any interleaved call — see header)
#   REASONING           reasoning mode: off | on | auto (default off)
#   SPEC_DECODE         MTP speculative decoding: on | off (default on).
#                       Drives the model path AND the flags together.
#   SPEC_DRAFT_N_MAX    draft tokens per step (default 2, a measured optimum)
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# Speculative decoding via the model's own MTP heads. SPEC_DECODE drives the
# model path AND the flags together on purpose: the spec flags are only valid
# against an MTP-weighted GGUF, and loading the MTP weights without enabling
# speculation silently measures nothing. Splitting them invites both mistakes.
SPEC_DECODE="${SPEC_DECODE:-on}"
if [[ "$SPEC_DECODE" == "on" ]]; then
    _default_model="$HOME/models/qwen3.6-mtp/Qwen3.6-35B-A3B-MTP-UD-Q4_K_XL.gguf"
elif [[ "$SPEC_DECODE" == "off" ]]; then
    _default_model="$HOME/models/qwen3.6/Qwen3.6-35B-A3B-UD-Q4_K_XL.gguf"
else
    echo "error: SPEC_DECODE must be 'on' or 'off', got: $SPEC_DECODE" >&2
    exit 1
fi
# n-max 2 is the measured optimum on a remote RTX 5090 (347.96 tok/s vs 329.51 at llama.cpp's
# default of 3, and 244.22 with --spec-draft-p-min 0.8). This Mac measured +13%
# at n-max 2 in bc#6947 but has NOT been swept; if you tune it here, record the
# numbers rather than copying that host's.
SPEC_DRAFT_N_MAX="${SPEC_DRAFT_N_MAX:-2}"
QWEN36_MODEL_PATH="${QWEN36_MODEL_PATH:-$_default_model}"
QWEN36_ALIAS="${QWEN36_ALIAS:-qwen3.6-35b-a3b-ud-q4-k-xl}"
QWEN36_PORT="${QWEN36_PORT:-8001}"
MAX_CTX="${MAX_CTX:-65536}"
KV_QUANT="${KV_QUANT:-q8_0}"
N_GPU_LAYERS="${N_GPU_LAYERS:-99}"
UBATCH="${UBATCH:-2048}"
PARALLEL_SLOTS="${PARALLEL_SLOTS:-1}"
ADVERTISED_CTX="${ADVERTISED_CTX:-65536}"
CACHE_RAM_MB="${CACHE_RAM_MB:-8192}"
REASONING="${REASONING:-off}"

PID_FILE="$REPO_ROOT/.burin/llama-qwen36.pid"
LOG_FILE="$REPO_ROOT/.burin/llama-qwen36.log"
SCREEN_NAME="burin-llama-qwen36-${QWEN36_PORT}"

log() { printf '\n\033[1;36m>>> %s\033[0m\n' "$*"; }

ensure_positive_int() {
    local name="$1"
    local value="$2"
    if [[ ! "$value" =~ ^[1-9][0-9]*$ ]]; then
        echo "error: $name must be a positive integer, got '$value'" >&2
        exit 1
    fi
}

validate_context_contract() {
    ensure_positive_int MAX_CTX "$MAX_CTX"
    ensure_positive_int PARALLEL_SLOTS "$PARALLEL_SLOTS"
    ensure_positive_int ADVERTISED_CTX "$ADVERTISED_CTX"
    ensure_positive_int UBATCH "$UBATCH"

    local per_slot_ctx
    per_slot_ctx=$((MAX_CTX / PARALLEL_SLOTS))
    if ((per_slot_ctx < ADVERTISED_CTX)); then
        cat >&2 <<EOF
error: llama.cpp per-slot context is ${per_slot_ctx}, but Burin advertises ${ADVERTISED_CTX} tokens for ${QWEN36_ALIAS}.
       llama.cpp divides --ctx-size across --parallel slots.
       Use PARALLEL_SLOTS=1, raise MAX_CTX to at least $((ADVERTISED_CTX * PARALLEL_SLOTS)),
       or update the active catalog/ADVERTISED_CTX together before using this route.
EOF
        exit 1
    fi
}

ensure_binary() {
    if ! command -v llama-server >/dev/null 2>&1; then
        echo "error: llama-server not on PATH — install with: brew install llama.cpp" >&2
        exit 1
    fi
}

ensure_model() {
    if [[ ! -f "$QWEN36_MODEL_PATH" ]]; then
        echo "error: model file not found: $QWEN36_MODEL_PATH" >&2
        echo "       download with:" >&2
        if [[ "$SPEC_DECODE" == "on" ]]; then
            echo "         hf download unsloth/Qwen3.6-35B-A3B-MTP-GGUF \\" >&2
            echo "           --include \"Qwen3.6-35B-A3B-UD-Q4_K_XL.gguf\" \\" >&2
            echo "           --local-dir ~/models/qwen3.6-mtp" >&2
            echo "       (note: the MTP weights live in a differently-NAMED repo" >&2
            echo "        under the SAME filename; rename locally to avoid confusion)" >&2
            echo "       or run with SPEC_DECODE=off to use the plain quant." >&2
        else
            echo "         hf download unsloth/Qwen3.6-35B-A3B-GGUF \\" >&2
            echo "           --include \"Qwen3.6-35B-A3B-UD-Q4_K_XL.gguf\" \\" >&2
            echo "           --local-dir ~/models/qwen3.6" >&2
        fi
        exit 1
    fi
}

is_running() {
    [[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null
}

listening_pids() {
    lsof -tiTCP:"$QWEN36_PORT" -sTCP:LISTEN 2>/dev/null || true
}

stop_stale_port_listeners() {
    local pids pid command
    pids="$(listening_pids)"
    [[ -n "$pids" ]] || return 0
    for pid in $pids; do
        if [[ -f "$PID_FILE" && "$pid" == "$(cat "$PID_FILE" 2>/dev/null)" ]]; then
            continue
        fi
        command="$(ps -p "$pid" -o comm= 2>/dev/null || true)"
        if [[ "$command" != *"llama-server"* ]]; then
            echo "error: port $QWEN36_PORT is occupied by non-llama-server pid $pid ($command)" >&2
            exit 1
        fi
        log "stopping stale llama-server listener pid $pid on port $QWEN36_PORT"
        kill "$pid" 2>/dev/null || true
        sleep 1
        kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null || true
    done
}

llama_args() {
    validate_context_contract
    LLAMA_ARGS=(
        --model "$QWEN36_MODEL_PATH"
        --alias "$QWEN36_ALIAS"
        --host 127.0.0.1
        --port "$QWEN36_PORT"
        --ctx-size "$MAX_CTX"
        --parallel "$PARALLEL_SLOTS"
        --n-gpu-layers "$N_GPU_LAYERS"
        --batch-size "$UBATCH"
        --ubatch-size "$UBATCH"
        --cache-type-k "$KV_QUANT"
        --cache-type-v "$KV_QUANT"
        --cache-ram "$CACHE_RAM_MB"
        --cache-idle-slots
        --jinja
        --reasoning-format deepseek
        --metrics
        --flash-attn on
    )
    if [[ "$SPEC_DECODE" == "on" ]]; then
        LLAMA_ARGS+=(--spec-type draft-mtp --spec-draft-n-max "$SPEC_DRAFT_N_MAX")
    fi
    if [[ "$REASONING" == "off" ]]; then
        LLAMA_ARGS+=(--chat-template-kwargs '{"enable_thinking":false}')
    else
        LLAMA_ARGS+=(--reasoning "$REASONING")
    fi
}

cmd_start() {
    ensure_binary
    ensure_model
    stop_stale_port_listeners
    if is_running; then
        log "llama-server already running (pid $(cat "$PID_FILE"))"
        return
    fi
    mkdir -p "$(dirname "$PID_FILE")"

    log "launching llama-server with $QWEN36_MODEL_PATH (alias: $QWEN36_ALIAS)"
    # `--jinja` picks up Qwen3.6's embedded chat template. By default we
    # disable template thinking through chat-template kwargs instead of
    # `--reasoning off`; recent llama.cpp builds have crashed on A3B Qwen
    # requests when using the latter switch.
    : > "$LOG_FILE"
    if command -v screen >/dev/null 2>&1; then
        screen -S "$SCREEN_NAME" -X quit >/dev/null 2>&1 || true
        screen -dmS "$SCREEN_NAME" \
            env \
            QWEN36_MODEL_PATH="$QWEN36_MODEL_PATH" \
            QWEN36_ALIAS="$QWEN36_ALIAS" \
            QWEN36_PORT="$QWEN36_PORT" \
            MAX_CTX="$MAX_CTX" \
            ADVERTISED_CTX="$ADVERTISED_CTX" \
            KV_QUANT="$KV_QUANT" \
            N_GPU_LAYERS="$N_GPU_LAYERS" \
            UBATCH="$UBATCH" \
            PARALLEL_SLOTS="$PARALLEL_SLOTS" \
            CACHE_RAM_MB="$CACHE_RAM_MB" \
            REASONING="$REASONING" \
            bash -lc 'exec "$1" foreground > "$2" 2>&1' _ "$0" "$LOG_FILE"
        local pid
        for _ in {1..20}; do
            pid="$(listening_pids | head -n 1)"
            if [[ -n "$pid" ]]; then
                echo "$pid" > "$PID_FILE"
                break
            fi
            sleep 1
        done
        if [[ ! -f "$PID_FILE" ]]; then
            echo "error: llama-server did not bind port $QWEN36_PORT; logs: $LOG_FILE" >&2
            [[ -f "$LOG_FILE" ]] && tail -40 "$LOG_FILE" >&2
            exit 1
        fi
    else
        llama_args
        nohup llama-server "${LLAMA_ARGS[@]}" > "$LOG_FILE" 2>&1 &
        echo $! > "$PID_FILE"
        disown "$(cat "$PID_FILE")" 2>/dev/null || true
    fi
    log "pid $(cat "$PID_FILE") — logs: $LOG_FILE"
    log "export LLAMACPP_BASE_URL=http://localhost:$QWEN36_PORT"
    log "export BURIN_EVAL_MODEL=local-qwen3.6-gguf"
}

cmd_foreground() {
    ensure_binary
    ensure_model
    mkdir -p "$(dirname "$PID_FILE")"
    echo $$ > "$PID_FILE"
    log "running llama-server in foreground with $QWEN36_MODEL_PATH (alias: $QWEN36_ALIAS)"
    log "export LLAMACPP_BASE_URL=http://localhost:$QWEN36_PORT"
    log "export BURIN_EVAL_MODEL=local-qwen3.6-gguf"
    llama_args
    exec llama-server "${LLAMA_ARGS[@]}"
}

cmd_stop() {
    screen -S "$SCREEN_NAME" -X quit >/dev/null 2>&1 || true
    if is_running; then
        local pid
        pid="$(cat "$PID_FILE")"
        log "stopping pid $pid"
        kill "$pid" 2>/dev/null || true
        sleep 1
        kill -0 "$pid" 2>/dev/null && kill -9 "$pid" || true
        rm -f "$PID_FILE"
    else
        log "not running"
        rm -f "$PID_FILE"
    fi
    stop_stale_port_listeners
}

cmd_status() {
    if is_running; then
        log "running (pid $(cat "$PID_FILE"))"
    else
        log "not running"
    fi
    echo
    log "probing $QWEN36_PORT/v1/models"
    curl -s "http://localhost:$QWEN36_PORT/v1/models" || echo "(not reachable)"
    echo
}

cmd_logs() {
    [[ -f "$LOG_FILE" ]] || { echo "no log file yet at $LOG_FILE" >&2; exit 1; }
    tail -f "$LOG_FILE"
}

cmd_restart() {
    cmd_stop
    cmd_start
}

cmd_wait_ready() {
    local timeout_s="${1:-120}"
    local elapsed=0
    log "waiting up to ${timeout_s}s for /v1/models"
    while [[ $elapsed -lt $timeout_s ]]; do
        if curl -fs "http://localhost:$QWEN36_PORT/v1/models" >/dev/null 2>&1; then
            sleep 2
            if ! curl -fs "http://localhost:$QWEN36_PORT/v1/models" >/dev/null 2>&1; then
                log "readiness probe passed once but server did not stay reachable"
                [[ -f "$LOG_FILE" ]] && tail -40 "$LOG_FILE"
                return 1
            fi
            log "ready"
            curl -s "http://localhost:$QWEN36_PORT/v1/models" | head -c 500
            echo
            return 0
        fi
        sleep 3
        elapsed=$((elapsed + 3))
    done
    log "timeout waiting for readiness; tailing log:"
    [[ -f "$LOG_FILE" ]] && tail -40 "$LOG_FILE"
    return 1
}

case "${1:-start}" in
    start)      cmd_start ;;
    foreground) cmd_foreground ;;
    stop)       cmd_stop ;;
    status)     cmd_status ;;
    logs)       cmd_logs ;;
    restart)    cmd_restart ;;
    wait)       cmd_wait_ready "${2:-120}" ;;
    *)
        echo "usage: $0 {start|foreground|stop|status|logs|restart|wait [seconds]}"
        exit 1
        ;;
esac
