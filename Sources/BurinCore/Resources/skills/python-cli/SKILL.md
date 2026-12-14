---
name: python-cli
description: Python command-line tool with Typer for argument parsing and Rich for beautiful terminal output.
when-to-use: User wants to scaffold a Python CLI tool using Typer and Rich.
user-invocable: true
disable-model-invocation: false
allowed-tools: [run, edit, look]
category: CLI
icon: terminal.fill
estimated-minutes: 2
tags: [python, cli, typer]
suggested-open-file: src/{{projectName}}/cli.py
prerequisites:
  - name: Python
    check-command: python3 --version
    version-regex: Python (\d+\.\d+\.\d+)
    min-version: 3.10.0
    install-hint: brew install python@3.12
    install-command: brew install python@3.12
    docs-url: https://www.python.org
    optional: false
version-check:
  package: typer
  registry: pypi
  last-known-version: 0.15.2
  last-updated: 2026-03-21
---

# Python CLI project scaffolder

Scaffold a Python CLI project using Typer and Rich. Create a well-structured package layout with a `src/` directory containing a Python package named after the project. The project should include:

- A `pyproject.toml` with project metadata, dependencies (`typer >= 0.15`, `rich >= 13.9`), and a `console_scripts` entry point.
- `src/{projectName}/__init__.py` with version info.
- `src/{projectName}/__main__.py` that allows running via `python -m {projectName}`.
- `src/{projectName}/cli.py` with a Typer app instance and a sample `hello` command that uses Rich for formatted output.
- A `tests/` directory with a `test_cli.py` containing a basic smoke test.
- A `.gitignore` for Python projects.

Use modern Python packaging conventions (`pyproject.toml`, no `setup.py`). The virtual environment should be created and dependencies installed. Make sure `python -m {projectName} --help` works after setup.

## Agent notes

After the setup steps run, the agent must create the source files (`pyproject.toml`, `__init__.py`, `__main__.py`, `cli.py`, `.gitignore`, `test_cli.py`). Use the `.venv/bin/python` interpreter for running the CLI. Typer 0.15+ includes its own type annotations and does not need `typing_extensions` for Python 3.10+.

## Setup

Run `scripts/setup.sh "$PROJECT_NAME" "$PARENT_DIR"` to scaffold the project, then `scripts/post-setup.sh "$PROJECT_PATH"` for post-setup steps (optional).
