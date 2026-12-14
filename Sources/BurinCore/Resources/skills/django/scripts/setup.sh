#!/usr/bin/env bash
# Scaffold a Django project with a virtual environment and SQLite migrations.
# Usage: setup.sh PROJECT_NAME PARENT_DIR
set -euo pipefail
PROJECT_NAME="${1:?project name required}"
PARENT_DIR="${2:?parent dir required}"
PROJECT_PATH="${PARENT_DIR}/${PROJECT_NAME}"

# Step 1: Create project directory (timeout 10s)
cd "${PARENT_DIR}"
mkdir -p "${PROJECT_NAME}"

# Step 2: Create Python virtual environment (timeout 30s)
cd "${PROJECT_PATH}"
python3 -m venv .venv

# Step 3: Install Django (timeout 120s)
cd "${PROJECT_PATH}"
.venv/bin/pip install django

# Step 4: Scaffold Django project (timeout 30s)
cd "${PROJECT_PATH}"
.venv/bin/django-admin startproject "${PROJECT_NAME}" .

# Step 5: Verify Django installation (timeout 15s)
cd "${PROJECT_PATH}"
.venv/bin/python -c "import django; print(django.get_version())"

# Step 6: Run initial database migrations (timeout 60s; optional — failure tolerated)
cd "${PROJECT_PATH}"
.venv/bin/python manage.py migrate || true
