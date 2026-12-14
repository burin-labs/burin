#!/usr/bin/env bash
# Scaffold a TypeScript npm package with tsup and vitest.
# Usage: setup.sh PROJECT_NAME PARENT_DIR
set -euo pipefail
PROJECT_NAME="${1:?project name required}"
PARENT_DIR="${2:?parent dir required}"
PROJECT_PATH="${PARENT_DIR}/${PROJECT_NAME}"

# Step 1: Create project directory with source and test folders (timeout 10s)
cd "${PARENT_DIR}"
mkdir -p "${PROJECT_NAME}/src" "${PROJECT_NAME}/test"

# Step 2: Initialize package.json (timeout 15s)
cd "${PROJECT_PATH}"
npm init -y

# Step 3: Install TypeScript, tsup, and vitest (timeout 60s)
cd "${PROJECT_PATH}"
npm install -D typescript tsup vitest
