# Lifecycle Hooks

> Hooks run in the Mac app only. In the terminal app and in headless runs they
> do nothing, and a hook that blocks a tool in the Mac app blocks nothing there.
> Both say so at the start when hooks are set up.

Burin's lifecycle hooks are configured in `.burin/settings.json` under
`hooks`. Each hook entry runs a shell command when the selected event
fires. If the command writes to stdout, Burin interprets that output in
one of two ways:

- Plain text stdout: legacy compatibility mode. A single reminder is
  created with default metadata.
- JSON stdout: the canonical typed reminder envelope described below.

For declarative "when this event matches, remind me" policies, use
`.burin/reminders/*.toml` instead of a shell hook. The template directory
ships both [`templates/.burin/hooks/README.md`](../templates/.burin/hooks/README.md)
and worked reminder examples under
[`templates/.burin/reminders/`](../templates/.burin/reminders/).

## Declarative Reminder Rules

Reminder rules live at `.burin/reminders/<name>.toml`. Burin loads them at
session start, watches the directory for edits, and surfaces malformed files
as developer-channel reminders instead of silently ignoring them.

```toml
[reminder]
id = "edit-secrets"
event = "FileEdited"
body = "You just edited {{ event.path }}. Check that no secrets will be committed."
role_hint = "system"
ttl = 1
dedupe = "edit/secrets"
propagate = "session"
preserve = true
tags = ["secrets", "safety"]

[reminder.match]
path_glob = ".env*"
```

Supported match keys are `path_glob`, `tool_glob`, `output_size_min`,
`after_seconds`, and `threshold_pct`. `ttl`, `dedupe`, and `preserve` are
aliases for the canonical `ttl_turns`, `dedupe_key`, and
`preserve_on_compact` envelope fields. `body` can interpolate event payload
fields with `{{ }}`, such as `{{ event.path }}` or `{{ event.tool_name }}`.

## Reminder Envelope

Hook commands that want TTL, dedupe, propagation, or role control should
print a JSON object with a `reminders` array:

```json
{
  "reminders": [
    {
      "body": "Unsaved secrets in .env",
      "tags": ["secrets", "danger"],
      "dedupe_key": "edit/secrets",
      "ttl_turns": 3,
      "preserve_on_compact": true,
      "propagate": "all",
      "role_hint": "system"
    }
  ],
  "blockedMessage": "Optional; only used when the hook exits with code 2"
}
```

Notes:

- `reminders` is required for JSON output.
- At most 8 reminders may be emitted by one hook invocation.
- Unknown JSON keys are rejected.
- `additionalContext` and `additional_context` are removed. Emit
  `reminders` instead.
- `blockedMessage` and `blocked_message` are both accepted. The block
  message only applies when the command exits with status `2`.

## Example: SessionStart Memory Bootstrap

```json
{
  "hooks": {
    "SessionStart": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "python3 .burin/scripts/session_start_memory.py"
          }
        ]
      }
    ]
  }
}
```

Example script output:

```json
{
  "reminders": [
    {
      "body": "Recall: this repo expects isolated Swift scratch paths during tests.",
      "tags": ["memory", "repo-habit"],
      "dedupe_key": "session-start/test-scratch-path",
      "ttl_turns": 1,
      "role_hint": "developer"
    }
  ]
}
```

## Example: Stop Hook Commit Suggestion

```json
{
  "hooks": {
    "Stop": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "python3 .burin/scripts/stop_commit_suggestion.py"
          }
        ]
      }
    ]
  }
}
```

Example script output:

```json
{
  "reminders": [
    {
      "body": "Suggested commit title: Tighten hook reminder envelope validation",
      "tags": ["git", "commit"],
      "dedupe_key": "stop/commit-suggestion",
      "ttl_turns": 1,
      "propagate": "session",
      "role_hint": "developer"
    }
  ]
}
```

## Example: PreToolUse Dangerous Command Warning

This warns in the Mac app only.

```json
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "^run$",
        "hooks": [
          {
            "type": "command",
            "command": "python3 .burin/scripts/pre_tool_guard.py"
          }
        ]
      }
    ]
  }
}
```

Example script output:

```json
{
  "reminders": [
    {
      "body": "This command looks destructive. Confirm the target path before continuing.",
      "tags": ["safety", "run"],
      "dedupe_key": "pretool/destructive-run",
      "ttl_turns": 1,
      "preserve_on_compact": false,
      "propagate": "session",
      "role_hint": "system"
    }
  ]
}
```

## Blocking A Hook

If a hook should stop execution, print the JSON envelope if useful and
exit with status `2`. Burin treats exit code `2` as the canonical block
signal and surfaces `blockedMessage`/`blocked_message` as the reason.

Only status `2` blocks. A hook that fails in another way, runs into its time
limit, or cannot start gives a warning, and the tool runs. Blocking works in the
Mac app only.

The Mac app runs the prompt hook before saving your message. If the hook
blocks it, the message stays out of the saved chat. If you quit while that
hook is running, the message may be lost. Once the hook allows it, Burin
saves the message before preparing the turn. A later session-start hook
can stop the turn. The chat keeps the message so you can try again.
