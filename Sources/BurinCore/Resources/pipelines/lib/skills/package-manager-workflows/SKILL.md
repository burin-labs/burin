---
name: package-manager-workflows
short: Follow the lockfile and existing scripts; avoid global installs and package-manager drift.
description: Use this skill when a task involves package-manager commands, scripts, installs, lockfiles, or mixed-language repo setup across npm/pnpm/yarn/bun, Cargo, SwiftPM, uv, Poetry, pip, Bundler, Go modules, and similar ecosystems.
when-to-use: The project fingerprint includes package managers or lockfiles, or the task touches dependency install, build, test, or script commands.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
paths: ["package.json", "pnpm-lock.yaml", "yarn.lock", "package-lock.json", "bun.lock", "Cargo.lock", "Package.resolved", "uv.lock", "poetry.lock", "Gemfile.lock", "go.sum"]
---

# Package manager workflows

Let the repo choose the package manager. Lockfiles are contracts.

## Rules

- Prefer existing scripts over raw tool invocations. Inspect `package.json`,
  `Makefile`, `justfile`, `pyproject.toml`, `Cargo.toml`, or package docs before
  inventing a command.
- Do not mix package managers in one package. `pnpm-lock.yaml` means pnpm,
  `yarn.lock` means yarn, `package-lock.json` means npm, `bun.lock` means bun.
- Respect `packageManager` in `package.json` when present.
- Avoid global installs. Use `corepack`, `npx`, `pnpm dlx`, `uvx`, or the
  repo-local wrapper only when the repo already expects that path.
- Keep dependency changes explicit. If a new dependency is required, update the
  manifest and lockfile together.
- Use frozen/locked installs in CI-style checks when practical:
  `pnpm install --frozen-lockfile`, `npm ci`, `yarn install --immutable`,
  `uv sync --frozen`.
- In monorepos, run commands from the package root or pass the workspace/package
  selector used by the repo.
- Keep caches local when concurrent worktrees may run builds.

## Verification

- Run the narrow package script that covers the changed files.
- If a lockfile changed, run the package manager's install or lockfile check.
- For dependency updates, verify import/build/test surfaces that use the new
  dependency.
