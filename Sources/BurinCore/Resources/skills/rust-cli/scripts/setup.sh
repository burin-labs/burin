#!/usr/bin/env bash
# Scaffold a Rust CLI project with clap (derive macros).
# Usage: setup.sh PROJECT_NAME PARENT_DIR
set -euo pipefail
PROJECT_NAME="${1:?project name required}"
PARENT_DIR="${2:?parent dir required}"
PROJECT_PATH="${PARENT_DIR}/${PROJECT_NAME}"

# Step 1: Create Rust project with cargo (timeout 30s)
cd "${PARENT_DIR}"
cargo new "${PROJECT_NAME}"

# Step 2: Add clap dependency with derive feature (timeout 30s)
cd "${PROJECT_PATH}"
cargo add clap --features derive
