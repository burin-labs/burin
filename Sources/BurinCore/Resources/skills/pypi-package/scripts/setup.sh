#!/usr/bin/env bash
# Scaffold a Python package with src layout, hatchling build backend, and pytest.
# Usage: setup.sh PROJECT_NAME PARENT_DIR
set -euo pipefail
PROJECT_NAME="${1:?project name required}"
PARENT_DIR="${2:?parent dir required}"
PROJECT_PATH="${PARENT_DIR}/${PROJECT_NAME}"

# Step 1: Create project directory with src layout and tests (timeout 10s)
cd "${PARENT_DIR}"
mkdir -p "${PROJECT_NAME}/src/${PROJECT_NAME}" "${PROJECT_NAME}/tests"

# Step 2: Create virtual environment (timeout 30s)
cd "${PROJECT_PATH}"
python3 -m venv .venv

# Step 3: Install hatchling build backend and pytest (timeout 60s)
cd "${PROJECT_PATH}"
.venv/bin/pip install hatchling pytest
