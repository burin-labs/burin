#!/usr/bin/env bash
# Scaffold a Node.js CLI project with Commander and TypeScript.
# Usage: setup.sh PROJECT_NAME PARENT_DIR
set -euo pipefail
PROJECT_NAME="${1:?project name required}"
PARENT_DIR="${2:?parent dir required}"
PROJECT_PATH="${PARENT_DIR}/${PROJECT_NAME}"

# Step 1: Create project directory with commands subdir (timeout 10s)
cd "${PARENT_DIR}"
mkdir -p "${PROJECT_NAME}/src/commands"

# Step 2: Initialize package.json (timeout 15s)
cd "${PROJECT_PATH}"
npm init -y

# Step 3: Install Commander, TypeScript, tsx, and Node types (timeout 60s)
cd "${PROJECT_PATH}"
npm install commander && npm install -D typescript tsx @types/node
