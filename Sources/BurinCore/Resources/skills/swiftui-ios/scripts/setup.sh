#!/usr/bin/env bash
# Scaffold a SwiftUI iOS app using Swift Package Manager.
# Usage: setup.sh PROJECT_NAME PARENT_DIR
set -euo pipefail
PROJECT_NAME="${1:?project name required}"
PARENT_DIR="${2:?parent dir required}"
PROJECT_PATH="${PARENT_DIR}/${PROJECT_NAME}"

# Step 1: Create project directory with Sources, Models, and Views subdirs (timeout 10s)
cd "${PARENT_DIR}"
mkdir -p "${PROJECT_NAME}/Sources/${PROJECT_NAME}/Models" "${PROJECT_NAME}/Sources/${PROJECT_NAME}/Views"
