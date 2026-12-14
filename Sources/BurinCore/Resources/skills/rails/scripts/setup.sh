#!/usr/bin/env bash
# Scaffold a Ruby on Rails application with PostgreSQL.
# Usage: setup.sh PROJECT_NAME PARENT_DIR
set -euo pipefail
PROJECT_NAME="${1:?project name required}"
PARENT_DIR="${2:?parent dir required}"
PROJECT_PATH="${PARENT_DIR}/${PROJECT_NAME}"

# Step 1: Install Rails gem if not present (timeout 180s)
cd "${PARENT_DIR}"
gem list rails -i || gem install rails

# Step 2: Create Rails application with PostgreSQL (timeout 300s)
cd "${PARENT_DIR}"
rails new "${PROJECT_NAME}" --database=postgresql
