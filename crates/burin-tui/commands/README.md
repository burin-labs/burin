# burin-tui-commands

Slash-command framework for the Burin Rust/ratatui TUI.

## Pieces

- `parse` — `parse(input) -> Option<ParsedCommand { name, args }>`. Tokenizes
  `/name arg1 "quoted arg"` with single/double quotes and `\` escapes.
- `registry` — the static `COMMANDS` table of backed Rust TUI commands.
  `resolve`/`lookup` map any alias to its canonical command. Commands that need
  missing Harn/runtime contracts are omitted until those contracts exist.
- `context` — the `CommandContext` trait seam. The app implements it against
  its real stores + Harn bridge; handlers (and tests) only touch the trait, so
  the crate stays free of `burin-tui-engine`/harn. It depends only on
  `burin-tui-protocol` (for the ACP `method::*` constants) and `serde_json`.
- `dispatch` — `dispatch(ctx, parsed) -> CommandResult` routes each canonical
  command to a `CommandContext` method. `Ok(Some(msg))` / `Ok(None)` /
  `Err(msg)` are the user-visible command result shapes.

## Fully wired vs context-delegated

"Fully wired" = expressible entirely through first-class trait methods:

- mode/theme/language/approve/apply-mode/hud setters,
- `clear`/`cancel`/`quit`/`cost`/`help`,
- overlay openers (`changelog`, `timeline`, `subagents`, `channels`, `stats`,
  `sessions`+aliases, `prompts`, `skill-catalog`, model picker),
- toggles (`verbose`+`/v`, `accessibility`),
- staged-FS controls (`apply-mode`, `apply`, `discard-staged`),
- local policy commands (`permissions`, `approvals`) via the shared
  `burin-tui-permissions` crate,
- ACP-method senders (`fork`, `side`, `compact`) via `send_acp(method, params)`.
- messages the agent has not read (`pending`, `withdraw`, `replace`) via
  `pending_prompt_action`.
- skill catalog reads/runs/scaffolds (`skill list|show|run|create`) via the
  app-side SKILL.md scanner.
- voice diagnostics (`voice`) via the app-side recorder and Whisper capability
  probes.

"Context-delegated" = routed to a clearly-named delegating trait method the app
fills in: credentials (`keys`/`secrets`/`variables`),
memory/skills (`memory`/`skills`/`learn`/`harn-skills`), tool-call surfaces
(`copy`/`expand`/`peek`/`restore`/`debug`/`show-paste`), local Agents API attach,
anchors, integrations (`mcp`/`services`/`lsp`), `restart-harn`, model settings,
and the headless/subprocess-backed commands (`portal`, `usage`, `eval`, `scan`,
`import-pack`, ...).
