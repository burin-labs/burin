#!/usr/bin/env bash
# Scaffold a Flask REST API project with a Python virtual environment.
# Usage: setup.sh PROJECT_NAME PARENT_DIR
set -euo pipefail
PROJECT_NAME="${1:?project name required}"
PARENT_DIR="${2:?parent dir required}"
PROJECT_PATH="${PARENT_DIR}/${PROJECT_NAME}"

# Step 1: Create project directory (timeout 10s)
cd "${PARENT_DIR}"
mkdir -p "${PROJECT_NAME}"

# Step 2: Create Python virtual environment (timeout 30s)
cd "${PROJECT_PATH}"
python3 -m venv .venv

# Step 3: Install Flask (timeout 120s)
cd "${PROJECT_PATH}"
.venv/bin/pip install flask

# Step 4: Verify Flask installation (timeout 15s)
cd "${PROJECT_PATH}"
.venv/bin/python -c "import flask; print(flask.__version__)"
