---
name: flask-api
description: Flask REST API with Python. Includes a virtual environment, health endpoint, and development server configuration.
when-to-use: User wants to scaffold a Flask REST API backend in Python with a virtual environment.
user-invocable: true
disable-model-invocation: false
allowed-tools: [run, edit, look]
category: Web
icon: flask.fill
estimated-minutes: 2
tags: [flask, python, api, rest, backend, web]
suggested-open-file: app.py
prerequisites:
  - name: Python
    check-command: python3 --version
    version-regex: Python (\d+\.\d+\.\d+)
    min-version: 3.10.0
    install-hint: brew install python@3.12
    install-command: brew install python@3.12
    docs-url: https://www.python.org
    optional: false
  - name: pyenv
    check-command: pyenv --version
    version-regex: pyenv (\d+\.\d+\.\d+)
    install-hint: "pyenv is recommended for managing multiple Python versions. Install with: brew install pyenv"
    install-command: brew install pyenv
    docs-url: https://github.com/pyenv/pyenv
    optional: true
version-check:
  package: flask
  registry: pypi
  last-known-version: 3.1.0
  last-updated: 2026-03-21
---

# Flask API project scaffolder

Scaffold a new Flask REST API project with Python. Create the following structure:

1. Create the project directory.
2. Create a Python virtual environment in `.venv/`.
3. Activate the virtual environment and install `flask`.
4. Create `app.py` with:
   - A Flask application instance
   - A `GET /` route returning `{ "message": "Hello, World!" }` as JSON
   - A `GET /health` route returning `{ "status": "ok" }` as JSON
   - Proper JSON body parsing middleware
   - A main block that runs the dev server on port 5000 with `debug=True`
5. Create a `pyproject.toml` declaring Flask as a dependency.
6. Create a `.gitignore` with `.venv/`, `__pycache__/`, `*.pyc`, `.env`, and `instance/`.
7. Create a `.python-version` file with the current Python version.

Use Flask's `jsonify` for responses. The app should be runnable with `python app.py` or `flask run`.

## Agent notes

After running the setup steps, the agent must create `pyproject.toml`, `app.py`, `.gitignore`, and `.python-version` using file write tools. Always use `.venv/bin/pip` and `.venv/bin/python` to ensure the virtual environment is used — do not rely on `source activate` in non-interactive shells. Flask 3.1 uses the latest Werkzeug and supports async views natively.

## Setup

Run `scripts/setup.sh "$PROJECT_NAME" "$PARENT_DIR"` to scaffold the project, then `scripts/post-setup.sh "$PROJECT_PATH"` for post-setup steps (optional).
