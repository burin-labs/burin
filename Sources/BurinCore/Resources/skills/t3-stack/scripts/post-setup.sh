#!/usr/bin/env bash
# Optional post-setup: push Prisma schema to database and initialize git repository.
# Usage: post-setup.sh PROJECT_PATH
set -euo pipefail
PROJECT_PATH="${1:?project path required}"

# Optional: push Prisma schema to database (timeout 30s; failure is tolerated)
cd "${PROJECT_PATH}"
npx prisma db push || true

# Optional: initialize git repository (timeout 30s; failure is tolerated)
cd "${PROJECT_PATH}"
git init && git add -A && git commit -m 'Initial commit from T3 Stack template' || true
