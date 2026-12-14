#!/usr/bin/env bash
# Scaffold a Go CLI project with Cobra.
# Usage: setup.sh PROJECT_NAME PARENT_DIR
set -euo pipefail
PROJECT_NAME="${1:?project name required}"
PARENT_DIR="${2:?parent dir required}"
PROJECT_PATH="${PARENT_DIR}/${PROJECT_NAME}"

# Step 1: Create project directory with cmd subdir (timeout 10s)
cd "${PARENT_DIR}"
mkdir -p "${PROJECT_NAME}/cmd"

# Step 2: Initialize Go module (timeout 15s)
cd "${PROJECT_PATH}"
go mod init "${PROJECT_NAME}"

# Step 3: Add Cobra dependency (timeout 60s)
cd "${PROJECT_PATH}"
go get github.com/spf13/cobra@latest

# Step 4: Tidy module dependencies (timeout 30s)
cd "${PROJECT_PATH}"
go mod tidy
