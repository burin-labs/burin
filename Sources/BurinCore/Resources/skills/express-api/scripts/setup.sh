#!/usr/bin/env bash
# Scaffold an Express.js REST API with TypeScript.
# Usage: setup.sh PROJECT_NAME PARENT_DIR
set -euo pipefail
PROJECT_NAME="${1:?project name required}"
PARENT_DIR="${2:?parent dir required}"
PROJECT_PATH="${PARENT_DIR}/${PROJECT_NAME}"

# Step 1: Create project directory (timeout 10s)
cd "${PARENT_DIR}"
mkdir -p "${PROJECT_NAME}"

# Step 2: Initialize npm project (timeout 30s)
cd "${PROJECT_PATH}"
npm init -y

# Step 3: Install production dependencies (timeout 120s)
cd "${PROJECT_PATH}"
npm install express

# Step 4: Install dev dependencies (timeout 120s)
cd "${PROJECT_PATH}"
npm install -D typescript @types/express @types/node tsx
