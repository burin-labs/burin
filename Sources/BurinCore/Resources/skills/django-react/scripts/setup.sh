#!/usr/bin/env bash
# Scaffold a Django backend + React (Vite) frontend full-stack project.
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

# Step 3: Install Django and CORS headers (timeout 120s)
cd "${PROJECT_PATH}"
.venv/bin/pip install django django-cors-headers

# Step 4: Scaffold Django project using 'config' as the module name (timeout 30s)
cd "${PROJECT_PATH}"
.venv/bin/django-admin startproject config .

# Step 5: Verify backend dependencies (timeout 15s)
cd "${PROJECT_PATH}"
.venv/bin/python -c "import django, corsheaders"

# Step 6: Run initial database migrations (timeout 60s; optional — failure tolerated)
cd "${PROJECT_PATH}"
.venv/bin/python manage.py migrate || true

# Step 7: Create React frontend with Vite (timeout 60s)
cd "${PROJECT_PATH}"
npm create vite@latest frontend -- --template react-ts

# Step 8: Install frontend dependencies (timeout 120s)
cd "${PROJECT_PATH}/frontend"
npm install
