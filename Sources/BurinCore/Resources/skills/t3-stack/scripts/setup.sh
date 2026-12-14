#!/usr/bin/env bash
# Scaffold a T3 Stack project (Next.js + tRPC + Prisma + Tailwind).
# Usage: setup.sh PROJECT_NAME PARENT_DIR
set -euo pipefail
PROJECT_NAME="${1:?project name required}"
PARENT_DIR="${2:?parent dir required}"
PROJECT_PATH="${PARENT_DIR}/${PROJECT_NAME}"

# Step 1: Create T3 Stack project (timeout 180s)
cd "${PARENT_DIR}"
npm create t3-app@latest "${PROJECT_NAME}" -- --CI
