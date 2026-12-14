#!/usr/bin/env bash
# Optional post-setup: create database and commit initial state.
# Usage: post-setup.sh PROJECT_PATH
set -euo pipefail
PROJECT_PATH="${1:?project path required}"

# Optional: create database — requires PostgreSQL running (timeout 30s; failure is tolerated)
cd "${PROJECT_PATH}"
bin/rails db:create || true

# Optional: initial commit — rails new already runs git init (timeout 30s; failure is tolerated)
cd "${PROJECT_PATH}"
git add -A && git commit -m 'Initial commit from Rails template' || true
