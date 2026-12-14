#!/usr/bin/env bash
#
# local-mlx-qwen36-27b.sh — run a Qwen3.6 MLX build under `mlx_lm.server`
# (OpenAI-compatible) on Apple Silicon.
#
# NOTE ON THE NAME: the filename is kept for compatibility (it is referenced
# by local runtime configuration, docs, and the providers.toml
# comments). The default model is now the coding-tuned Qwen3.6-35B-A3B MoE
# (3B active params) rather than the older dense 27B vision model — the MoE is
# dramatically faster on this hardware and is the better local coding model,
# while sharing the exact weights lineage of the validated llama.cpp GGUF path
# on :8001 (Qwen3.6-35B-A3B-UD-Q4_K_XL).
#
# Pairs with Burin's `providers.mlx` entry (localhost:8002). Default variant is
# the 4-bit MLX (~22 GB on disk, fits 48 GB Macs comfortably alongside KV cache
# for long context). Override with MLX_VARIANT=q8 for the higher-precision
# build.
#
# Server choice: mlx_lm.server (text MoE), NOT mlx_vlm.server. The Qwen3.6-35B
# coding MoE is text-only, and mlx_lm is the lighter/faster server for it.
# Unlike mlx_vlm, mlx_lm.server's /health returns a bare {"status": "ok"}; the
# served checkpoint identity is read from /v1/models instead (which enumerates
# the HF cache). Harn's model-info probe checks the served identity.
#
# Identity contract:
#   The HF repo id (MLX_MODEL_ID) is the canonical identifier used both when
#   preloading the model (--model) and when Burin sends a chat completion. The
#   installer keeps the model in HF cache (HF_HOME) so loading by repo id
#   resolves without re-downloading. /v1/models reports the repo id when it is
#   resolvable from the cache, so Burin's `model` field must byte-match it.
#
# Usage:
#   scripts/local-mlx-qwen36-27b.sh [start|stop|status|logs|restart|wait|smoketest]
#
# First-time setup:
#   scripts/install-mlx-server.sh           # 4-bit (default)
#   MLX_VARIANT=q8 scripts/install-mlx-server.sh   # higher precision
#
# Environment overrides:
#   MLX_VENV_DIR     venv path (default ~/.burin/mlx-venv)
#   MLX_MODELS_DIR   HF cache root passed as HF_HOME
#                    (default ~/models/qwen3.6-35b-a3b-mlx/hf-cache)
#   MLX_VARIANT      q4 | q8 (default q4)
#   MLX_MODEL_ID     HF repo id to serve (default matches the variant)
#   MLX_PORT         bind port (default 8002 — distinct from vLLM:8000,
#                    llamacpp:8001)
#   MLX_HOST         bind host (default 127.0.0.1)
#   MAX_TOKENS       per-request generation cap (default 81920)
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

VENV_DIR="${MLX_VENV_DIR:-$HOME/.burin/mlx-venv}"
MODELS_DIR="${MLX_MODELS_DIR:-$HOME/models/qwen3.6-35b-a3b-mlx/hf-cache}"
VARIANT="${MLX_VARIANT:-q4}"
MLX_PORT="${MLX_PORT:-8002}"
MLX_HOST="${MLX_HOST:-127.0.0.1}"
MAX_TOKENS="${MAX_TOKENS:-81920}"

case "$VARIANT" in
    q4) DEFAULT_REPO="unsloth/Qwen3.6-35B-A3B-UD-MLX-4bit" ;;
    q8) DEFAULT_REPO="unsloth/Qwen3.6-35B-A3B-MLX-8bit" ;;
    *)
        echo "error: unknown MLX_VARIANT '$VARIANT' (expected q4 | q8)" >&2
        exit 1
        ;;
esac

MLX_MODEL_ID="${MLX_MODEL_ID:-$DEFAULT_REPO}"

PID_FILE="$REPO_ROOT/.burin/mlx-qwen36-27b.pid"
LOG_FILE="$REPO_ROOT/.burin/mlx-qwen36-27b.log"

log() { printf '\n\033[1;36m>>> %s\033[0m\n' "$*"; }

ensure_venv() {
    if [[ ! -f "$VENV_DIR/bin/activate" ]]; then
        echo "error: MLX venv not found at $VENV_DIR" >&2
        echo "       run: scripts/install-mlx-server.sh" >&2
        exit 1
    fi
}

# Confirm the .safetensors blobs are fully materialized so `start` doesn't
# appear to succeed only to spend 30+ minutes streaming weights in the
# background (or, worse, find only metadata + zero-byte .incomplete blobs from
# an interrupted download — the failure mode this guard exists to catch).
ensure_cached_snapshot() {
    local found
    found="$(HF_HOME="$MODELS_DIR" "$VENV_DIR/bin/python" - <<'PY' "$MLX_MODEL_ID" 2>/dev/null || true
import sys
from pathlib import Path
from huggingface_hub import snapshot_download
try:
    root = Path(
        snapshot_download(
            repo_id=sys.argv[1],
            local_files_only=True,
            allow_patterns=["*.safetensors"],
        )
    )
except Exception:
    sys.exit(1)
if not any(root.glob("*.safetensors")):
    sys.exit(1)
print(root)
PY
)"
    if [[ -n "$found" ]]; then
        return
    fi
    echo "error: $MLX_MODEL_ID weights are not fully downloaded under HF_HOME=$MODELS_DIR" >&2
    echo "       run: MLX_VARIANT=$VARIANT scripts/install-mlx-server.sh" >&2
    exit 1
}

is_running() {
    [[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null
}

cmd_start() {
    ensure_venv
    ensure_cached_snapshot
    if is_running; then
        log "mlx_lm.server already running (pid $(cat "$PID_FILE"))"
        return
    fi
    mkdir -p "$(dirname "$PID_FILE")"

    log "launching mlx_lm.server with $MLX_MODEL_ID at $MLX_HOST:$MLX_PORT"
    # --model preloads at startup so the first chat request doesn't pay the
    # weight-load latency. mlx_lm resolves the repo id against HF_HOME.
    HF_HOME="$MODELS_DIR" nohup "$VENV_DIR/bin/python" -m mlx_lm server \
        --model "$MLX_MODEL_ID" \
        --host "$MLX_HOST" \
        --port "$MLX_PORT" \
        --max-tokens "$MAX_TOKENS" \
        > "$LOG_FILE" 2>&1 &
    echo $! > "$PID_FILE"
    log "pid $(cat "$PID_FILE") — logs: $LOG_FILE"
    log "export MLX_BASE_URL=http://localhost:$MLX_PORT"
    log "export BURIN_EVAL_MODEL=local-qwen3.6-27b"
}

cmd_stop() {
    if is_running; then
        local pid
        pid="$(cat "$PID_FILE")"
        log "stopping pid $pid"
        kill "$pid" 2>/dev/null || true
        for _ in 1 2 3 4 5; do
            kill -0 "$pid" 2>/dev/null || break
            sleep 1
        done
        kill -0 "$pid" 2>/dev/null && kill -9 "$pid" || true
        rm -f "$PID_FILE"
    else
        log "not running"
        rm -f "$PID_FILE"
    fi
}

cmd_status() {
    if is_running; then
        log "running (pid $(cat "$PID_FILE"))"
    else
        log "not running"
    fi
    echo
    log "probing /v1/models"
    curl -s "http://localhost:$MLX_PORT/v1/models" || echo "(not reachable)"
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

# Wait until the server is reachable AND has finished loading the model.
# mlx_lm.server /health returns {"status": "ok"} as soon as FastAPI is up —
# well before --model finishes mapping weights — so we require /v1/models to
# list the served repo id, which only happens once the model is resolvable.
# The double sample at the end catches the crash-after-load case.
cmd_wait_ready() {
    local timeout_s="${1:-180}"
    local elapsed=0
    log "waiting up to ${timeout_s}s for /v1/models to list $MLX_MODEL_ID"
    while (( elapsed < timeout_s )); do
        local models
        if models="$(curl -fs --max-time 2 "http://localhost:$MLX_PORT/v1/models" 2>/dev/null)" \
           && grep -Fq "\"$MLX_MODEL_ID\"" <<<"$models"; then
            sleep 2
            if ! curl -fs --max-time 2 "http://localhost:$MLX_PORT/health" >/dev/null 2>&1; then
                log "readiness probe passed once but server did not stay reachable"
                [[ -f "$LOG_FILE" ]] && tail -40 "$LOG_FILE"
                return 1
            fi
            log "ready"
            echo "$models"
            return 0
        fi
        sleep 3
        elapsed=$((elapsed + 3))
    done
    log "timeout waiting for readiness; tailing log:"
    [[ -f "$LOG_FILE" ]] && tail -40 "$LOG_FILE"
    return 1
}

# Full lifecycle smoke test:
#   1. start the server if it's not already running
#   2. wait for /v1/models to list the served repo id
#   3. probe /v1/models twice with a gap (catch crash-after-load)
#   4. send one minimal chat/completions request and require 200 OK
#   5. stop the server iff we started it
# Global so the EXIT trap (run after this function has returned) can still
# decide whether to stop the server. Bash `local` is dynamically scoped and
# goes out of scope before traps fire.
_smoketest_started_server=0

_smoketest_cleanup() {
    if (( _smoketest_started_server == 1 )); then
        log "stopping server (started by smoketest)"
        cmd_stop || true
    fi
}

cmd_smoketest() {
    ensure_venv
    ensure_cached_snapshot

    _smoketest_started_server=0
    if ! is_running; then
        cmd_start
        _smoketest_started_server=1
    fi
    trap _smoketest_cleanup EXIT

    if ! cmd_wait_ready "${MLX_SMOKETEST_READY_TIMEOUT:-180}"; then
        return 1
    fi

    log "probing /v1/models (twice)"
    if ! curl -fs --max-time 5 "http://localhost:$MLX_PORT/v1/models" >/dev/null; then
        log "first /v1/models probe failed"
        return 1
    fi
    sleep 2
    if ! curl -fs --max-time 5 "http://localhost:$MLX_PORT/v1/models" >/dev/null; then
        log "second /v1/models probe failed — server crashed after first response"
        [[ -f "$LOG_FILE" ]] && tail -40 "$LOG_FILE"
        return 1
    fi

    log "asserting /v1/models lists $MLX_MODEL_ID"
    local models
    models="$(curl -fs --max-time 5 "http://localhost:$MLX_PORT/v1/models")"
    if ! grep -Fq "\"$MLX_MODEL_ID\"" <<<"$models"; then
        log "served-model mismatch — got: $models"
        return 1
    fi

    log "sending minimal chat completion"
    local body
    body=$(cat <<JSON
{
  "model": "$MLX_MODEL_ID",
  "messages": [{"role": "user", "content": "Reply with a single word."}],
  "max_tokens": 8,
  "stream": false
}
JSON
)
    local response
    if ! response="$(curl -fs --max-time 120 \
        -H "Content-Type: application/json" \
        -d "$body" \
        "http://localhost:$MLX_PORT/v1/chat/completions")"; then
        log "chat completion request failed"
        [[ -f "$LOG_FILE" ]] && tail -40 "$LOG_FILE"
        return 1
    fi
    if ! grep -q '"choices"' <<<"$response"; then
        log "chat completion response missing choices: $response"
        return 1
    fi

    log "smoketest passed"
}

case "${1:-start}" in
    start)     cmd_start ;;
    stop)      cmd_stop ;;
    status)    cmd_status ;;
    logs)      cmd_logs ;;
    restart)   cmd_restart ;;
    wait)      cmd_wait_ready "${2:-180}" ;;
    smoketest) cmd_smoketest ;;
    *)
        echo "usage: $0 {start|stop|status|logs|restart|wait [seconds]|smoketest}"
        exit 1
        ;;
esac
