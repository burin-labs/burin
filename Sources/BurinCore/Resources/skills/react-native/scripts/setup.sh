#!/usr/bin/env bash
# Scaffold a React Native app with Expo and TypeScript.
# Usage: setup.sh PROJECT_NAME PARENT_DIR
set -euo pipefail
PROJECT_NAME="${1:?project name required}"
PARENT_DIR="${2:?parent dir required}"
PROJECT_PATH="${PARENT_DIR}/${PROJECT_NAME}"

# Step 1: Create Expo app with TypeScript template (timeout 120s)
cd "${PARENT_DIR}"
npx create-expo-app@latest "${PROJECT_NAME}" --template blank-typescript
