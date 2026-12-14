# TUI and headless guidance

- The Rust TUI is the default `burin` product and links Harn in-process.
  Headless/eval uses the same execution substrate.
- Keep orchestration, transcript, completion, and lifecycle semantics in Harn.
  TUI modules own input, rendering, native approvals, and host capabilities.
- Commands come from the authoritative command catalog. Preserve explicit
  dispatch class and parity across TUI, headless, and IDE projections.
- Harn owns wire vocabulary. Hand-maintained Rust protocol types must remain
  parity-tested against generated artifacts.
- Controls must acknowledge deterministic immediate, turn-boundary, or
  lifecycle behavior; never infer completion or liveness from prose.
- Replacing a file's whole contents belongs to `burin-tui-durable-file`. Never
  hand-roll a staging file and a rename; `pnpm run check:durable-writes` fails
  the build if you do. Read those files back with its `read`,
  `read_to_string` or `open`. They retry a Windows open that races a
  replacement, and the same check fails a writing module that uses `std::fs`.
- Keep targets lane-local across worktrees. Do not share mutable Cargo output.
- Run Rust format, clippy, and targeted crate tests through the root Make
  targets. Pass focused Cargo arguments with `ARGS=...`; exercise both
  interactive and headless canonical paths for shared behavior.
- A red in the full `burin-tui-app` suite is attributable only from
  `make test-app`: fresh state roots, no ambient credentials or model
  selection, one test thread. Compare two runs with
  `scripts/tui-app-suite.sh compare`; do not diagnose a rotating red from a
  bare `cargo test -p burin-tui-app`.
- User-visible TUI changes require one `changelog.d/<id>.<category>.md`
  fragment. Do not hand-edit `crates/burin-tui/CHANGELOG.md` Unreleased.
- Verify keyboard/focus behavior and terminal resize/reconnect states for UI
  changes.
