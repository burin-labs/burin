---
name: django
description: Django web project with Python. Includes project scaffolding, virtual environment, and SQLite database ready to go.
when-to-use: User wants to scaffold a Django web project in Python with a ready-to-go SQLite database.
user-invocable: true
disable-model-invocation: false
allowed-tools: [run, edit, look]
category: Web
icon: building.2.fill
estimated-minutes: 2
tags: [django, python, web, fullstack, orm]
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
  - name: pyenv
    check-command: pyenv --version
    version-regex: pyenv (\d+\.\d+\.\d+)
    install-hint: "pyenv is recommended for managing multiple Python versions. Install with: brew install pyenv"
    install-command: brew install pyenv
    docs-url: https://github.com/pyenv/pyenv
    optional: true
version-check:
  package: django
  registry: pypi
  last-known-version: 5.1.0
  last-updated: 2026-03-21
---

# Django project scaffolder

Scaffold a new Django project with Python. Create the following structure:

1. Create the project directory.
2. Create a Python virtual environment in `.venv/`.
3. Install `django` into the virtual environment.
4. Run `django-admin startproject` using the project name, with `.` to place files in the current directory (not a nested subdirectory).
5. Create a `pyproject.toml` declaring Django as a project dependency.
6. Create a `.gitignore` with `.venv/`, `__pycache__/`, `*.pyc`, `.env`, `db.sqlite3`, `media/`, and `staticfiles/`.
7. Run initial migrations with `python manage.py migrate`.

The resulting project should have:

- `manage.py` at the project root
- A Django settings module in `{projectName}/settings.py`
- `urls.py` with the admin site wired up
- A working SQLite database after migrations

Verify the project runs with `python manage.py runserver`. The dev server runs on port 8000 by default.

## Agent notes

After running the setup steps, the agent must create `pyproject.toml` and `.gitignore` using file write tools. The `django-admin startproject` command with `.` at the end places `manage.py` in the project root rather than creating a nested directory. Always use `.venv/bin/python` and `.venv/bin/pip` for commands. Django 5.1 requires Python 3.10+. The project name used in `startproject` must be a valid Python identifier (no hyphens — use underscores).

## Setup

Run `scripts/setup.sh "$PROJECT_NAME" "$PARENT_DIR"` to scaffold the project, then `scripts/post-setup.sh "$PROJECT_PATH"` for post-setup steps (optional).
