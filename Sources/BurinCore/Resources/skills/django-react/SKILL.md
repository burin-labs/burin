---
name: django-react
description: Full-stack application with a Django backend API and a React + Vite frontend. Python and TypeScript working together.
when-to-use: User wants a full-stack app with a Django backend API and a React + Vite TypeScript frontend.
user-invocable: true
disable-model-invocation: false
allowed-tools: [run, edit, look]
category: Full-stack
icon: rectangle.split.2x1.fill
estimated-minutes: 4
tags: [django, react, python, typescript, fullstack]
suggested-open-file: manage.py
prerequisites:
  - name: Python
    check-command: python3 --version
    version-regex: Python (\d+\.\d+\.\d+)
    min-version: 3.10.0
    install-hint: brew install python@3.12
    install-command: brew install python@3.12
    docs-url: https://www.python.org
    optional: false
  - name: Node.js
    check-command: node --version
    version-regex: v(\d+\.\d+\.\d+)
    min-version: 18.0.0
    install-hint: brew install node
    install-command: brew install node
    docs-url: https://nodejs.org
    optional: false
version-check:
  package: django
  registry: pypi
  last-known-version: 5.1.0
  last-updated: 2026-03-21
---

# Django + React project scaffolder

Scaffold a full-stack project with Django as the backend API and React (Vite) as the frontend. Create the following structure:

1. Create the project root directory.
2. Backend setup (project root):
   - Create a Python virtual environment in `.venv/`.
   - Install `django` and `django-cors-headers`.
   - Run `django-admin startproject config .` (use `config` as the Django project name).
   - Add `corsheaders` to `INSTALLED_APPS` and middleware in `config/settings.py`.
   - Configure CORS to allow `localhost:5173` (Vite dev server).
   - Add a simple API endpoint at `/api/health/` returning JSON.
   - Create a `pyproject.toml` declaring the backend dependencies.
   - Run initial migrations.
3. Frontend setup (`frontend/` subdirectory):
   - Create a Vite React TypeScript app in `frontend/`.
   - Install dependencies.
   - Configure `vite.config.ts` to proxy `/api` requests to `localhost:8000`.
   - Update `src/App.tsx` to fetch from `/api/health/` and display the result.
4. Create a root `.gitignore` covering both Python and Node.js artifacts.
5. Create a README with instructions to run both servers.

The development workflow uses two terminals: `python manage.py runserver` for the backend (port 8000) and `cd frontend && npm run dev` for the frontend (port 5173). The Vite proxy handles API requests during development.

## Agent notes

After running setup steps, the agent must:

1. Create `pyproject.toml` for the backend and `.gitignore` using file write tools.
2. Update `config/settings.py` to add `'corsheaders'` to `INSTALLED_APPS` and `'corsheaders.middleware.CorsMiddleware'` to `MIDDLEWARE`, and set `CORS_ALLOWED_ORIGINS` to include `http://localhost:5173`.
3. Create a simple API view and wire it into `config/urls.py`.
4. Configure `frontend/vite.config.ts` with a proxy for `/api` to `http://localhost:8000`.
5. Update `frontend/src/App.tsx` to demonstrate fetching from the API.

The Django project is named `config` (not the user's project name) to avoid Python import issues with hyphens. Always use `.venv/bin/python` for Django commands.

## Setup

Run `scripts/setup.sh "$PROJECT_NAME" "$PARENT_DIR"` to scaffold the project, then `scripts/post-setup.sh "$PROJECT_PATH"` for post-setup steps (optional).
