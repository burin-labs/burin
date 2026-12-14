#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
if [ -z "${BURIN_HARN_REPO_ROOT:-}" ]; then
  if [ -d "${PROJECT_ROOT}/../harn" ]; then
    BURIN_HARN_REPO_ROOT="${PROJECT_ROOT}/../harn"
  else
    BURIN_HARN_REPO_ROOT="${HOME}/projects/harn"
  fi
fi
DEST_BIN_DIR="${BURIN_HARN_GUARD_NEURAL_DEST:-${PROJECT_ROOT}/Sources/BurinCore/Resources/bin}"
TARGET_DIR="${CARGO_TARGET_DIR:-${TMPDIR:-/tmp}/burin-harn-guard-neural-target}"

if [ ! -d "${BURIN_HARN_REPO_ROOT}" ]; then
  echo "Error: Harn checkout not found at ${BURIN_HARN_REPO_ROOT}" >&2
  echo "       Set BURIN_HARN_REPO_ROOT=/path/to/harn." >&2
  exit 1
fi

echo "==> Building Harn guard-neural companion"
echo "    repo:       ${BURIN_HARN_REPO_ROOT}"
echo "    target dir: ${TARGET_DIR}"
cargo build \
  --manifest-path "${BURIN_HARN_REPO_ROOT}/Cargo.toml" \
  --target-dir "${TARGET_DIR}" \
  --release \
  -p harn-cli \
  --features guard-neural

mkdir -p "${DEST_BIN_DIR}"
cp "${TARGET_DIR}/release/harn" "${DEST_BIN_DIR}/harn-guard-neural"
chmod +x "${DEST_BIN_DIR}/harn-guard-neural"

echo "==> Wrote ${DEST_BIN_DIR}/harn-guard-neural"
"${DEST_BIN_DIR}/harn-guard-neural" --version
