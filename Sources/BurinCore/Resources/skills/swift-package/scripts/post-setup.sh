#!/usr/bin/env bash
# Optional post-setup: build and test the package, then initialize git repository.
# Usage: post-setup.sh PROJECT_PATH
set -euo pipefail
PROJECT_PATH="${1:?project path required}"

# Optional: build and test the package (timeout 120s; failure is tolerated)
cd "${PROJECT_PATH}"
swift build && swift test || true

# Optional: initialize git repository (timeout 30s; failure is tolerated)
cd "${PROJECT_PATH}"
git init && git add -A && git commit -m 'Initial commit from Swift package template' || true
