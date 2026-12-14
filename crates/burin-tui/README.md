# burin-tui (Rust/ratatui)

Native Rust ACP-client TUI for Burin. The interactive `burin` binary links the
Harn runtime in-process; it does not spawn a separate Node or `harn serve acp`
process.

## Interface language

The terminal interface supports English, Spanish, French, German, Brazilian
Portuguese, Italian, Japanese, Korean, and Simplified Chinese. It follows
`LC_ALL`, then `LC_MESSAGES`, then `LANG`. Override the choice for one launch:

```sh
BURIN_LOCALE=ja burin
```

Supported codes are `en`, `es`, `fr`, `de`, `pt-BR`, `it`, `ja`, `ko`, and
`zh-Hans`. Regional locale names such as `fr_CA.UTF-8` work too. Unsupported
languages use English. Language selection applies at launch. Slash commands,
keyboard shortcuts, code, and your conversation content keep their original
spelling. The conversation language setting controls the agent's replies
separately from the interface language.

## Conversation forks

`/fork [title]` and `/side [title]` fork the current history after Harn acknowledges
its durable boundary. `/side 0 [title]` uses the acknowledged beginning boundary.
`/fork-to-new-session <path>` uses the same current-history boundary before loading
the child and changing its project root.

Selected-message forks (`/side N` with `N > 0`) are unavailable while the live
conversation lacks canonical source-event identities. A displayed message count
cannot identify a durable history position. These commands refuse without a fork
or a fallback to current history. Truncate and rewind retain their runtime-owned
count semantics.

## Crates

- `app` — entry point, terminal lifecycle, event loop, layout.
- `render` — ratatui drawing.
- `state` — client state stores.
- `widgets` — reusable ratatui widgets.
- `protocol` — typed ACP request/event wrappers.
- `util` — shared leaf helpers (home/`~/.burin` paths, provider catalog/model
  resolution, safe `serde_json::Value` getters, ratatui `TestBackend` snapshot
  helper). Depends on no other `burin-tui-*` crate.
- `host` — thin ACP host adapter for project/session/runtime facts and
  permission decisions. Deterministic filesystem, git, process, search, scanner,
  and code-index behavior lives in `harn-hostlib`.
- `engine` — in-process ACP client over `harn_serve::run_acp_channel_server` +
  `Transport` trait. It installs the default `harn-hostlib` builtins into each
  ACP VM.

## Dev loop (velocity)

New here? Run `cargo xtask setup` once, then `cargo xtask doctor` any time.
The full velocity playbook lives in [`DEVELOPMENT.md`](./DEVELOPMENT.md).

- `cargo run -p burin-tui-app` — run the TUI (press `q`/`Esc` to quit).
- `cargo xtask ci` — run the fast-lane CI checks locally before pushing.
- `bacon` — background `cargo check`; `bacon test` / `bacon clippy`.
- `cargo xtask gallery` — render any accepted `.snap` scene as a framed
  screenshot; `cargo xtask snap` reviews/accepts snapshot diffs.
- `burin-tui-testkit` — spawn the TUI in a real PTY and drive it end to end.
- Fast builds: `cargo xtask setup` applies the right per-platform linker lever
  (`mold` on Linux, kept out of committed config; macOS/Windows keep their
  platform defaults). See [`DEVELOPMENT.md`](./DEVELOPMENT.md) for the full story.

## harn dependency

The engine crate pins harn by **git tag** matching repo-root `.harn-version`
(`harn-serve`, `harn-vm`, and `harn-hostlib` are not on public crates.io).
