---
name: pypi-package
description: Python package with pyproject.toml, src layout, and pytest for testing. Ready to publish to PyPI.
when-to-use: User wants to scaffold a publishable Python package with pyproject.toml, src layout, and pytest.
user-invocable: true
disable-model-invocation: false
allowed-tools: [run, edit, look]
category: Library
icon: shippingbox.fill
estimated-minutes: 2
tags: [python, pypi, library, package]
suggested-open-file: src/{{projectName}}/core.py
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
  package: hatchling
  registry: pypi
  last-known-version: 1.27.0
  last-updated: 2026-03-21
---

# Python package (PyPI) scaffolder

Scaffold a Python package using modern `pyproject.toml`-based packaging. Create the following structure:

- `pyproject.toml` with `[build-system]` using `hatchling`, `[project]` metadata (name, version `0.1.0`, description, `requires-python >= 3.10`), and optional test dependencies (`pytest`).
- `src/{projectName}/__init__.py` with `__version__ = "0.1.0"` and a docstring.
- `src/{projectName}/core.py` with a sample public function including type hints and a docstring.
- `tests/__init__.py` (empty).
- `tests/test_core.py` with a basic pytest test for the sample function.
- `.gitignore` for Python projects (ignoring `__pycache__/`, `*.egg-info/`, `dist/`, `.venv/`, `.pytest_cache/`).

Create a virtual environment and install the package in editable mode with test dependencies. Verify tests pass with `pytest`. Use `hatchling` as the build backend — it is the modern standard and requires minimal configuration.

## Agent notes

After setup steps, the agent must create `pyproject.toml`, `src/{projectName}/__init__.py`, `src/{projectName}/core.py`, `tests/__init__.py`, `tests/test_core.py`, and `.gitignore`. The `pyproject.toml` should define `[project.optional-dependencies] test = ["pytest"]` so the editable install can include test deps. Use `hatchling` (not setuptools) as the build backend for a cleaner configuration.

## Setup

Run `scripts/setup.sh "$PROJECT_NAME" "$PARENT_DIR"` to scaffold the project, then `scripts/post-setup.sh "$PROJECT_PATH"` for post-setup steps (optional).
