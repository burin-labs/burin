---
name: environment-secrets
short: Treat `.env` and secret stores as sensitive; inspect key names and examples, not secret values.
description: Use this skill when a task touches .env files, environment variables, API keys, CI secrets, direnv, mise/asdf tool versions, dotenv loading, or provider credentials. Use it to preserve privacy while fixing local setup, test config, and deployment wiring.
when-to-use: The project contains .env examples, direnv/mise/asdf config, CI secret references, or the task mentions credentials, provider keys, environment variables, local setup, or secret redaction.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
paths: [".env*", ".envrc", ".tool-versions", ".mise.toml", "mise.toml", ".github/workflows/**"]
---

# environment and secrets

Environment files are configuration interfaces and secret boundaries. The agent
should learn the shape of the interface without exposing secret values.

## Rules

- Do not print or copy secret values into chat, logs, commits, tests, or docs.
- Prefer reading `.env.example`, README setup sections, typed config schemas, and
  CI variable names before reading `.env`.
- If a real `.env` must be inspected, list key names or presence checks only.
- Keep provider keys in the user's existing store. Do not invent fake permanent
  keys, commit local `.env`, or widen ignore rules without checking existing
  policy.
- Preserve shell-specific env syntax:
  - POSIX/bash/zsh one-shot: `FOO=bar command`
  - fish one-shot: `env FOO=bar command`
  - direnv: edit `.envrc`, then `direnv allow`
- Use typed config validation where the project already has it.
- For CI, document required secret names and protected environment gates instead
  of embedding values.

## Verification

- Verify with presence checks, schema validation, or a command that consumes the
  environment without echoing it.
- Redact any accidental secret-looking output before summarizing.
- After editing setup docs, ensure `.gitignore` still protects real local
  secret files.
