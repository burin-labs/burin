#!/usr/bin/env bash
# Optional post-setup: initialize git repository.
# Usage: post-setup.sh PROJECT_PATH
set -euo pipefail
PROJECT_PATH="${1:?project path required}"

# Optional: initialize git repository (timeout 30s; failure is tolerated)
cd "${PROJECT_PATH}"
git init && git add -A && git commit -m 'Initial commit from React Native Expo template' || true
