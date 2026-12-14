#!/usr/bin/env bash
# Scaffold a React + Vite project with TypeScript.
# Usage: setup.sh PROJECT_NAME PARENT_DIR
set -euo pipefail
PROJECT_NAME="${1:?project name required}"
PARENT_DIR="${2:?parent dir required}"
PROJECT_PATH="${PARENT_DIR}/${PROJECT_NAME}"

# Step 1: Create Vite project with React TypeScript template (timeout 60s)
cd "${PARENT_DIR}"
npm create vite@latest "${PROJECT_NAME}" -- --template react-ts

# Step 2: Install dependencies (timeout 120s)
cd "${PROJECT_PATH}"
npm install
