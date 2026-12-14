---
name: ci-workflows
short: Read CI job definitions and logs before fixing failures; reproduce the exact job command when possible.
description: Use this skill when fixing, authoring, or debugging CI workflows, failing checks, job logs, matrix jobs, path filters, merge gates, or local reproduction for GitHub Actions, Buildkite, GitLab CI, CircleCI, or Azure Pipelines.
when-to-use: The project has CI configuration or the task mentions failing checks, workflow files, job logs, or merge gates.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
paths: [".github/workflows/**", ".buildkite/**", ".gitlab-ci.yml", ".circleci/**", "azure-pipelines.yml", "bitrise.yml"]
---

# CI workflows

Treat CI as executable project documentation. Read the job before changing code.

## Rules

- Find the failing job command, working directory, matrix values, service
  containers, env vars, and path filters.
- Reproduce the narrow command locally when possible. If the job uses a package
  subdirectory, run from that subdirectory.
- Do not hide failures with `continue-on-error`, broad skips, looser path
  filters, or deleted checks unless the user explicitly asks for that policy
  change.
- Keep OS differences visible. A command that passes on macOS may fail on Linux
  or Windows because of path separators, shell dialect, GNU/BSD flags, locale,
  or case sensitivity.
- For flaky jobs, compare at least two logs before guessing. Look for timeout,
  ordering, shared state, network, and wall-clock assumptions.
- If using GitHub Actions, `gh run view --log` and `gh pr checks` are the useful
  first tools when authenticated.

## Verification

- Run the exact command from the workflow when practical.
- If exact reproduction is too expensive, run the closest narrower command and
  state the remaining CI-only gap.
- For workflow edits, validate YAML syntax and any action-specific generated
  files the repo already checks.
