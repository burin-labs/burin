#!/usr/bin/env bash
#
# install-mlx-server.sh — first-time install of mlx-lm and the default
# Qwen3.6-35B-A3B 4-bit MLX weights for Burin's `mlx` provider.
#
# Idempotent: rerun anytime to repair the venv or re-download weights.
# Default model is the coding-tuned Qwen3.6-35B-A3B MoE (3B active params),
# the fast Apple-native local coding route; override with MLX_VARIANT=q8 to
# pull the higher-precision build. Set MLX_MODEL_ID to download another
# mlx-lm-compatible HF repo into the same HF cache layout.
#
# The downloaded snapshot lives in the Hugging Face cache (HF_HOME),
# which lets `mlx_lm.server --model <HF_REPO_ID>` and Burin's chat
# completion requests share the same identity string. mlx_lm.server reports
# the served checkpoint id via /v1/models, so Burin's `model` field must
# byte-match the preload identifier.
#
# Usage:
#   scripts/install-mlx-server.sh           # 4-bit (default, ~22 GB)
#   MLX_VARIANT=q8 scripts/install-mlx-server.sh   # 8-bit (higher precision)
#   MLX_MODEL_ID=mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit \
#       scripts/install-mlx-server.sh       # local coding-candidate override
#
# Storage layout:
#   MLX_MODELS_DIR   sets HF_HOME for the download + later server start.
#                    Default: ~/models/qwen3.6-35b-a3b-mlx/hf-cache. The model
#                    ends up under
#                      $MLX_MODELS_DIR/hub/models--<owner>--<repo>/.
#
# Version requirements:
#   mlx-lm           >= 0.26  (for the `mlx_lm server` entrypoint + /v1/...)
#   huggingface_hub  >= 1.0   (for the `hf` CLI; `huggingface-cli` is a
#                              deprecated stub since 1.0 and refuses to
#                              run in 1.14+)
#
set -euo pipefail

VENV_DIR="${MLX_VENV_DIR:-$HOME/.burin/mlx-venv}"
MODELS_DIR="${MLX_MODELS_DIR:-$HOME/models/qwen3.6-35b-a3b-mlx/hf-cache}"
VARIANT="${MLX_VARIANT:-q4}"
LEGACY_LOCAL_DIR="${MLX_LEGACY_LOCAL_DIR:-$HOME/models/qwen3.6-27b}"

case "$VARIANT" in
    q4) DEFAULT_REPO="unsloth/Qwen3.6-35B-A3B-UD-MLX-4bit" ;;
    q8) DEFAULT_REPO="unsloth/Qwen3.6-35B-A3B-MLX-8bit" ;;
    *)
        echo "error: unknown MLX_VARIANT '$VARIANT' (expected q4 | q8)" >&2
        exit 1
        ;;
esac
REPO="${MLX_MODEL_ID:-$DEFAULT_REPO}"

log() { printf '\n\033[1;36m>>> %s\033[0m\n' "$*"; }

# Apple Silicon check — MLX is Metal-only.
if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
    echo "error: MLX requires Apple Silicon (arm64 macOS); detected $(uname -s)/$(uname -m)" >&2
    exit 1
fi

# Python 3.11+ via uv (preferred) or system python3.
ensure_python() {
    if command -v uv >/dev/null 2>&1; then
        echo "uv"
        return
    fi
    if command -v python3 >/dev/null 2>&1; then
        echo "python3"
        return
    fi
    echo "error: neither uv nor python3 found on PATH" >&2
    echo "       install one with: brew install uv  (recommended)" >&2
    exit 1
}

PY_RUNNER="$(ensure_python)"

log "creating venv at $VENV_DIR (runner: $PY_RUNNER)"
mkdir -p "$(dirname "$VENV_DIR")"

if [[ ! -d "$VENV_DIR" ]]; then
    if [[ "$PY_RUNNER" == "uv" ]]; then
        uv venv "$VENV_DIR" --python 3.11
    else
        python3 -m venv "$VENV_DIR"
    fi
fi

# shellcheck disable=SC1091
source "$VENV_DIR/bin/activate"

log "installing mlx-lm + huggingface_hub"
if [[ "$PY_RUNNER" == "uv" ]]; then
    uv pip install --upgrade pip
    uv pip install "mlx-lm>=0.26" "huggingface_hub>=1.0"
else
    pip install --upgrade pip
    pip install "mlx-lm>=0.26" "huggingface_hub>=1.0"
fi

# Newer huggingface_hub ships an `hf` entrypoint and turns `huggingface-cli`
# into a deprecation stub. Refuse to silently fall back to the stub — that
# path now exits non-zero in huggingface_hub 1.14+.
if ! "$VENV_DIR/bin/hf" --version >/dev/null 2>&1; then
    echo "error: huggingface_hub installed without the 'hf' CLI." >&2
    echo "       expected huggingface_hub>=1.0; got $("$VENV_DIR"/bin/python -c 'import huggingface_hub; print(huggingface_hub.__version__)')" >&2
    exit 1
fi

if [[ -d "$LEGACY_LOCAL_DIR/$(basename "$REPO")" && "$LEGACY_LOCAL_DIR" != "$MODELS_DIR" ]]; then
    log "note: legacy local-dir layout detected at $LEGACY_LOCAL_DIR/$(basename "$REPO")"
    log "      it is not used by the new HF-cache layout; delete it to reclaim disk:"
    log "        rm -rf \"$LEGACY_LOCAL_DIR/$(basename "$REPO")\""
fi

log "downloading $REPO into $MODELS_DIR (HF_HOME)"
mkdir -p "$MODELS_DIR"
HF_HOME="$MODELS_DIR" "$VENV_DIR/bin/hf" download "$REPO"

log "install complete"
echo
echo "  Served-model name: $REPO"
echo "  HF cache root:     $MODELS_DIR"
echo
echo "Next:"
echo "  MLX_MODELS_DIR=$MODELS_DIR MLX_MODEL_ID=$REPO scripts/local-mlx-qwen36-27b.sh start"
echo "  MLX_MODELS_DIR=$MODELS_DIR MLX_MODEL_ID=$REPO scripts/local-mlx-qwen36-27b.sh smoketest"
echo "  export MLX_BASE_URL=http://localhost:8002"
echo "  export BURIN_EVAL_MODEL=local-qwen3.6-mlx"
echo
echo "To enable Burin's auto-launch on first chat: export BURIN_AUTO_START_MLX=1"
