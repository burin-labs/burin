---
name: dependency-maintenance
short: Use the repo's lockfile and package manager; make dependency changes small, auditable, and reversible.
description: Use this skill when upgrading, adding, removing, pinning, auditing, or troubleshooting third-party dependencies. Use it for CVEs, license risk, lockfile drift, Renovate/Dependabot config, package-manager migration, and major-version upgrade plans.
when-to-use: The project contains lockfiles or dependency-bot config, or the task mentions dependencies, packages, CVEs, audits, licenses, upgrades, pins, or lockfile conflicts.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
paths: ["package-lock.json", "pnpm-lock.yaml", "yarn.lock", "bun.lockb", "Cargo.lock", "go.sum", "uv.lock", "poetry.lock", "Pipfile.lock", "Gemfile.lock", "composer.lock", "gradle.lockfile", ".github/dependabot.yml", ".github/dependabot.yaml", "renovate.json"]
---

# dependency maintenance

Dependency work is release engineering. Keep changes narrow and preserve the
repo's package-manager contract.

## Rules

- Detect the authoritative manager from lockfiles and repo scripts. Do not mix
  npm/pnpm/yarn/bun or pip/poetry/uv unless the repo already does.
- Change manifests and lockfiles with the package manager, not by hand, unless
  the repo documents a generated-file workflow.
- Prefer one concern per change: security patch, package add, package removal,
  or major migration.
- For CVEs, identify whether the vulnerable package is direct or transitive and
  whether an override/resolution is temporary.
- For major upgrades, read release notes or migration docs when current behavior
  may have changed.
- Do not install packages globally to fix project-local failures.
- Treat license/compliance claims as findings for review, not legal advice.

## Verification

- Run the package-manager install/check command that proves the lockfile is
  coherent.
- Run the narrow tests/build/typecheck covering the dependency's call sites.
- For audits, report tool version, advisory source, remaining findings, and any
  temporary overrides.
