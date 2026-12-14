#!/usr/bin/env bash
# Scaffold a Python CLI project with Typer and Rich.
# Usage: setup.sh PROJECT_NAME PARENT_DIR
set -euo pipefail
PROJECT_NAME="${1:?project name required}"
PARENT_DIR="${2:?parent dir required}"
PROJECT_PATH="${PARENT_DIR}/${PROJECT_NAME}"

# Step 1: Create project directory (timeout 10s)
cd "${PARENT_DIR}"
mkdir -p "${PROJECT_NAME}"

# Step 2: Create virtual environment (timeout 30s)
cd "${PROJECT_PATH}"
python3 -m venv .venv

# Step 3: Create source package and tests directories (timeout 10s)
cd "${PROJECT_PATH}"
mkdir -p "src/${PROJECT_NAME}" tests

# Step 4: Install Typer and Rich (timeout 60s)
cd "${PROJECT_PATH}"
.venv/bin/pip install typer rich
