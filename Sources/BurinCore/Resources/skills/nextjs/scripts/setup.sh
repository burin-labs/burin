#!/usr/bin/env bash
# Scaffold a Next.js 15 project with TypeScript, Tailwind, ESLint, and App Router.
# Usage: setup.sh PROJECT_NAME PARENT_DIR
set -euo pipefail
PROJECT_NAME="${1:?project name required}"
PARENT_DIR="${2:?parent dir required}"
PROJECT_PATH="${PARENT_DIR}/${PROJECT_NAME}"

# Step 1: Create Next.js project with TypeScript, Tailwind, ESLint, and App Router (timeout 120s)
cd "${PARENT_DIR}"
npx create-next-app@latest "${PROJECT_NAME}" --ts --tailwind --eslint --app --no-src-dir --no-import-alias
