# Hooks And Reminder Rules

`.burin/hooks/` is for imperative lifecycle hooks: shell scripts or commands
that can inspect state, call tools, and optionally block an action. They run in
the Mac app only, so they block nothing in the terminal app or in headless runs.

`.burin/reminders/*.toml` is for declarative ambient context: simple rules that
match lifecycle event payloads and emit typed system reminders without a shell
script. Use reminder rules for local "when X happens, remind me Y" policies;
use hooks when the response needs custom code or blocking behavior.

See [`docs/hooks.md`](../../../docs/hooks.md) for the hook envelope and
reminder-rule schema.
