# TUI keybinding policy

This document captures the project's invariants about specific reserved
key chords in the TUI. Today it is intentionally short — only one chord
is locked down — but every future PR that adds or alters a chord should
extend this file in the same commit. The Rust TUI's default command table lives
at `crates/burin-tui/input/src/defaults.rs`, and user override parsing/conflict
resolution lives under `crates/burin-tui/input/src/`.

## Ctrl+D — DebugOverlay toggle (issue #870)

**`Ctrl+D` is reserved exclusively for the DebugOverlay toggle.**

Pressing `Ctrl+D` always:

1. Opens the DebugOverlay if it is closed, or
2. Toggles its layout (compact ↔ expanded) if it is already open.

It does **not** trigger any of:

- EOF / "send empty buffer" semantics in the composer.
- Exit / quit / disconnect from the agent.
- Delete or discard the current session, conversation, or staged write.
- Any chord chained with another modifier.

### Why lock it down?

OpenCode binds `Ctrl+D` to **both** "exit" and "delete session" depending
on context, which is a documented foot-gun: muscle memory built up
toggling a debug pane suddenly destroys a session because a different
surface was focused. As Burin grows more affordances (per-tool-call
`/restore`, staged-mode `/discard`, etc) the temptation to context-overload
`Ctrl+D` will keep coming up. Cap it now.

Destructive operations must use **explicit, unambiguous** invocations:

- `/quit` — exit the TUI.
- `/discard` — discard the staged batch.
- `/clear` — clear the current conversation.
- `Ctrl+C` — cancel an in-flight run (and only that; a second `Ctrl+C` is
  required to exit, with the standard 130 exit code).

### How it's enforced

Three layers:

1. **Source of truth.** `crates/burin-tui/input/src/defaults.rs` binds
   `ctrl+d` only to `tui.toggleDebug`, and `VALID_COMMANDS` rejects unknown
   user-supplied command IDs.
2. **Runtime merge.** `crates/burin-tui/input/src/keymap.rs` applies
   `keybindings.json` removals/additions and rejects same-context conflicts
   before the terminal UI starts accepting input.
3. **Documentation.** This file plus the `/help` keyboard-shortcuts
   table, both of which carry the warning that `Ctrl+D` is reserved.

If you legitimately need to rebind `Ctrl+D` for an accessibility profile
(e.g. a chord-disabled keyboard), add an override to your local
`keybindings.json`:

```json
[
  { "key": "ctrl+d", "command": "-burin.tui.toggleDebug" },
  { "key": "f12", "command": "burin.tui.toggleDebug" }
]
```

The `-` prefix removes the default binding; the second entry rebinds the
DebugOverlay toggle to `F12`. (See `docs/customization/keybindings.md`
for the full file-format reference.)

### Out of scope

- Re-binding `Ctrl+D` to anything other than the overlay toggle.
  Muscle-memory stability is more valuable than the chord itself.
- Centralized dispatch table (issue #837 / H4). That is a separate
  refactor; the policy here is the load-bearing piece and will plug into
  the table without semantic changes when H4 lands.
