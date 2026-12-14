#!/usr/bin/env bash
# Optional post-setup: install package in editable mode, then initialize git repo.
# Usage: post-setup.sh PROJECT_PATH
set -euo pipefail
PROJECT_PATH="${1:?project path required}"

# Optional: install package in editable mode with test extras (timeout 60s; failure tolerated)
cd "${PROJECT_PATH}"
.venv/bin/pip install -e '.[test]' || true

# Optional: initialize git repository (timeout 30s; failure is tolerated)
cd "${PROJECT_PATH}"
git init && git add -A && git commit -m 'Initial commit from Python package template' || true
