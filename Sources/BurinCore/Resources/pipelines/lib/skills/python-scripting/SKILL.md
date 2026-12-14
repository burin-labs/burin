---
name: python-scripting
short: Use modern Python typing, virtualenv-aware commands, pytest conventions, and package-local tooling for Python projects.
description: Python project guidance for pyproject-based packages, pytest, virtual environments, and typed code.
when-to-use: The repository contains Python source, pyproject.toml, requirements files, or pytest tests.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
---

# Python Scripting

Respect the project's selected environment and package manager.

- Session: `${HARN_SESSION_ID}`.
- Prefer `.venv/bin/python`, `uv run`, Poetry, or the existing wrapper scripts when present.
- Keep type hints and imports consistent with nearby code.
- Prefer standard-library parsers for established formats over custom parsing loops. Modules such as `csv`, `json`, and `urllib.parse` add no package dependency; use APIs available in the project's Python version. Follow an explicit request for a manual implementation instead.
- Use pytest's existing fixture and assertion style.
- Avoid global environment changes; keep caches and generated files out of commits unless requested.
- Package layout typically under `src/<pkg>/` or a top-level `<pkg>/`, tests under `tests/test_*.py`. Match the `pyproject.toml` or `setup.cfg` layout.
- Tests use pytest: `def test_foo(): assert widget.normalize("  a  ") == "a"`. unittest (`class FooTests(unittest.TestCase)`) is common in older repos — match the neighbor.
- Imports go top-of-file, grouped as stdlib → third-party → local, usually auto-sorted by isort/ruff.
- Verification: `pytest -q` for the suite, `pytest tests/test_foo.py::test_bar -q` for a focused run. If the repo uses `uv`, prefer `uv run pytest ...`. Run `mypy` or `ruff` when the project configures them.
- Do not `pip install` new packages without a concrete need — add to `pyproject.toml` / `requirements.txt` if genuinely required.
