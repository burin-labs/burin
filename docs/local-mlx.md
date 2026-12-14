# Local MLX runtime (Apple Silicon)

Burin's `mlx` provider runs MLX text models under
[`mlx-lm`](https://github.com/ml-explore/mlx-lm)'s OpenAI-compatible
server. The default lifecycle script serves Unsloth's Qwen3.6-35B-A3B
4-bit build on port 8002, next to vLLM (`local`, 8000) and llama.cpp
(`llamacpp`, 8001), so all three can co-exist on the same Mac.

## Version requirements

- Python 3.11 or newer.
- `mlx-lm>=0.26` for `mlx_lm server` and stable `/v1/...` endpoints.
- `huggingface_hub>=1.0` for the `hf` CLI. `huggingface-cli` is a
  deprecation stub in 1.0+.

`scripts/install-mlx-server.sh` installs these. If you upgrade in place,
run the installer again to reconcile the venv and model cache.

### Known unsupported / broken versions

- `mlx-lm < 0.26`: `mlx_lm server` or OpenAI-compatible routes may be
  missing. Fix with `pip install -U "mlx-lm>=0.26"`.
- `huggingface_hub < 1.0`: `hf` CLI is not installed, so the installer
  download step fails. Fix with `pip install -U "huggingface_hub>=1.0"`.
- `huggingface_hub == 1.14.x` with `huggingface-cli`: the deprecated
  command exits non-zero. The installer uses `hf download`.

To repair after a broken upgrade:

```sh
source ~/.burin/mlx-venv/bin/activate
pip install --force-reinstall "mlx-lm>=0.26" "huggingface_hub>=1.0"
```

## Identity contract

`mlx_lm.server` reports a bare `/health` response, so readiness and
identity are confirmed through `/v1/models`. Older `mlx-vlm` servers
reported the loaded model through `/health.loaded_model`; Burin still
tolerates that shape for compatibility.

To avoid an unload+reload thrash on every chat completion, the request's
`model` field must byte-match the string passed as `--model` at server
start. The installer stores the model in `HF_HOME`
(`$MLX_MODELS_DIR/hub/models--<owner>--<repo>/...`), and the lifecycle
script preloads by the HF repo id, so Burin's provider catalog (`id =
"unsloth/Qwen3.6-35B-A3B-UD-MLX-4bit"`) round-trips cleanly with no
re-download.

Harn's model-info readiness probe verifies model identity.

## Candidate override

The installer and launcher share the same `MLX_MODEL_ID` contract. To
evaluate a different MLX candidate, download it and serve it with the
same repo id:

```sh
MLX_MODEL_ID=mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit \
  MLX_MODELS_DIR=~/models/qwen3-coder-30b-a3b-mlx/hf-cache \
  scripts/install-mlx-server.sh

MLX_MODEL_ID=mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit \
  MLX_MODELS_DIR=~/models/qwen3-coder-30b-a3b-mlx/hf-cache \
  scripts/local-mlx-qwen36-27b.sh smoketest
```

After the smoke test, set `MLX_BASE_URL=http://localhost:8002` and use a
matching `mlx:` model route or catalog alias for evals. The model field
must byte-match the `MLX_MODEL_ID` used to launch the server.

## Smoke test

A single command exercises the full lifecycle:

```sh
scripts/local-mlx-qwen36-27b.sh smoketest
```

The subcommand:

1. Starts the server if it is not running and remembers whether it
   should stop the server on exit.
2. Waits for `/v1/models` to list `$MLX_MODEL_ID`, with a 2-second
   double-sample to catch crash-after-load.
3. Probes `/v1/models` twice with a gap.
4. Asserts `/v1/models` still lists the configured identity.
5. Sends one minimal `/v1/chat/completions` request and requires a
   `choices` payload.
6. Stops the server iff the smoke test started it.

The smoke test runs against the same `MLX_MODEL_ID`, `MLX_PORT`, and
`MLX_HOST` environment variables as `start`:

```sh
MLX_VARIANT=q8 scripts/local-mlx-qwen36-27b.sh smoketest
```

That verifies the 8-bit build end-to-end against a fresh launch.

## Migrating from the old local-dir layout

Older installs put weights under a local directory such as
`~/models/qwen3.6-27b/Qwen3.6-27B-UD-MLX-4bit/` via
`hf download --local-dir`. The current layout uses
`HF_HOME=~/models/qwen3.6-35b-a3b-mlx/hf-cache` so the HF repo id
resolves directly.

After running the updated installer, the legacy directory is no longer
referenced. Delete it to reclaim disk:

```sh
rm -rf ~/models/qwen3.6-27b/Qwen3.6-27B-UD-MLX-4bit
```

The installer prints this hint when it detects the legacy layout.
