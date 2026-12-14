---
name: codebase-etiquette
short: "Respect repo-local instructions, ownership boundaries, generated-file rules, and concurrent work before editing or landing changes."
description: Use this skill when a repository has agent instructions, contribution docs, code ownership metadata, generated artifacts, or multiple active worktrees.
when-to-use: The project contains AGENTS.md, CLAUDE.md, CONTRIBUTING.md, CODEOWNERS, PR templates, changelog fragments, or other repo-local workflow rules.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
paths: ["AGENTS.md", "CLAUDE.md", "CONTRIBUTING.md", "CODEOWNERS", ".github/**", "changelog.d/**"]
---

# Codebase Etiquette

Treat repository instructions as part of the API. The fastest correct path is
usually to follow the local workflow exactly.

## Before editing

- Read the nearest repo instructions that apply to the touched files.
- Inspect status and active worktrees. Assume unrelated changes belong to the
  user or another agent.
- Identify the ownership boundary: product host, runtime, connector, cloud
  service, generated artifact, docs, or tests. Put the change where that
  boundary says it belongs.
- Prefer existing helpers and patterns over new abstractions.

## While editing

- Keep the patch scoped to the requested behavior and its necessary tests,
  docs, generated outputs, or changelog fragment.
- Do not opportunistically refactor surrounding code unless it removes real
  complexity from the requested change.
- Do not edit generated files by hand unless the repo's instructions say the
  file is source-like. Run the generator or leave the artifact untouched.
- Add comments only when they explain a non-obvious invariant, security
  boundary, or compatibility requirement.
- Keep secret values, tokens, local paths, and machine-specific assumptions out
  of code, docs, logs, and transcripts.

## Verification

- Start with the narrowest check that proves the change, then broaden based on
  blast radius and repo guidance.
- If a command is expensive or long-running, run it in a controlled background
  session with clear log capture and resource isolation.
- Treat passing tests as evidence, not proof. For agent behavior, inspect the
  transcript or run artifact that shows the model received and used the right
  context.

## Multi-Repo Changes

- Put each kind of behavior in the repo that owns it:
  - Reusable runtime behavior goes in the runtime repo.
  - Connector behavior goes in the connector repo.
  - Hosted service behavior goes in the cloud repo.
  - Product prompting and UX behavior go in the product repo.
- When a downstream repo consumes an upstream runtime or connector change,
  update the version pin first. Verify the downstream surface only after the
  upstream behavior is actually available.
