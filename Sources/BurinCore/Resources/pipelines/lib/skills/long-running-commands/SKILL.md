---
name: long-running-commands
short: Run expensive builds, dev servers, evals, and watchers with explicit handles, logs, budgets, and cleanup.
description: Use this skill when starting slow builds, test suites, dev servers, evals, model servers, watchers, or background commands. Use it to avoid blocking the session, losing output, leaking processes, or overloading shared worktrees and machines.
when-to-use: The task involves builds, tests, servers, evals, watchers, long-running scripts, local model services, or background command coordination.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
paths: ["package.json", "Cargo.toml", "Package.swift", "Makefile", "justfile", "Taskfile.yml", ".github/workflows/**"]
---

# long-running commands

Long commands need an operating plan: start them with a handle, preserve logs,
poll deliberately, and clean up before finishing.

## Rules

- If a command may run for more than about 30 seconds, do not run it in the
  foreground. Start it in the background when the tool surface supports that,
  or use a terminal/session handle that can be polled.
- Capture the command, cwd, environment overrides, log path or session id, and
  why it is running.
- Avoid running multiple heavy local agent/model/build loops concurrently on the
  same machine unless the user explicitly allows it.
- For dev servers, use a non-conflicting port, record the URL, and verify the
  server is reachable before handing it to the user.
- For watchers, model servers, and databases, define the stop command before
  starting.
- Poll for signal, not noise: first failure line, completion marker, URL ready,
  or test summary.
- Do not finish the turn while a command you started still needs attention.

## Verification

- Record exit status for finite commands.
- For background services, verify readiness and either stop them or explicitly
  tell the user what remains running.
- If a command is still running by design, keep enough log context to resume
  debugging without restarting from scratch.
