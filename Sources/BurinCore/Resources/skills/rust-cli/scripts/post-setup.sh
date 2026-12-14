#!/usr/bin/env bash
# Optional post-setup: build the project to verify setup.
# Usage: post-setup.sh PROJECT_PATH
set -euo pipefail
PROJECT_PATH="${1:?project path required}"

# Optional: build project to verify setup (timeout 180s; failure is tolerated)
cd "${PROJECT_PATH}"
cargo build || true
