# TUI changelog

User-visible changes in the Burin TUI.

Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/);
versioning is [SemVer](https://semver.org/spec/v2.0.0.html).

To record a change while iterating, drop a changelog fragment in
`changelog.d/` (see `changelog.d/README.md`). The quick path writes one for
you:

```sh
pnpm run tui:changelog "short note"          # defaults to changed
pnpm run tui:changelog --added "..."
pnpm run tui:changelog --fixed "..."
```

Each fragment is `changelog.d/<id>.<category>.md` — one file per change, so two
PRs never collide on `## Unreleased`. The release command assembles
`## Unreleased` from the fragments when it folds the next version.

To cut a release (folds the fragments into a dated heading, deletes them, and
bumps repo-root `VERSION`):

```sh
pnpm run tui:bump patch       # bug fixes, polish
pnpm run tui:bump minor       # new commands, modes, large UX shifts
pnpm run tui:bump major       # breaking removals
```

The pre-commit hook fails on TUI commits over 150 LOC unless a new
`changelog.d/` fragment is staged. Bypass with `BURIN_SKIP_TUI_CHANGELOG=1`
for WIP commits.

## Unreleased

<!-- Entries live as fragments in changelog.d/ until the next release folds
them in here. Do not hand-edit this section; add a fragment instead. -->

## 0.3.1 — 2026-06-27

### Added

- The TUI now surfaces agent-emitted artifacts (charts, diagrams, tables)
  as a timeline notice showing the runtime's degraded plain-text fallback,
  so artifact output is visible inline rather than dropped. The live
  chart/diagram/table view remains a GUI feature.
- The TUI now surfaces a dismissible advisory notice when the runtime's
  deterministic loop/thrash detection trips (`loop_stuck`). The notice is
  advisory only — the run is never auto-stopped, so you can let it continue,
  steer it, or stop it yourself (#1513).
- Added a destructive-command safety floor on the agent run path: the agent can never execute a project-root-or-wider wipe, a hard `git reset`, `git clean -fd`/`-fdx`, a force-push, a raw `dd of=`/`mkfs`/fork-bomb, or a shell redirect over a tracked source file — in any approval mode, including full-auto and headless. The floor hard-denies even when the active policy or a prior "always allow" grant would approve.
- Concurrent-agent coordination (MVP, default-OFF behind `agent.peer_coordination`): when two agents run in one checkout, the second to start detects the first via a per-checkout presence lease and auto-pivots into an isolated git worktree on overlapping file targets, so agents no longer silently clobber each other's edits.
- Added a generic `/run <entry.harn> [prompt...]` command that runs a chosen
  Harn program (any `.harn` entrypoint — a skill, persona, or program) in the
  in-process engine, streaming its tool-call approvals through the existing
  approval modal instead of a blocking subprocess. A trivial demo program ships
  at `crates/burin-tui/harn/personas/hello.harn`.
- The headless/eval host now implements `project.metadata_get` and
  `project.metadata_set`, reviving the per-directory `build_gotchas` learning
  loop on the Rust eval surface. Gotchas the agent records are persisted to
  `.harn/directory-metadata.json` and resurface hierarchically (a gotcha
  learned under `scala/` is offered again when working under `scala/sub/`).

### Changed

- Moved task and dry-run runtime state into the TUI pipeline-input contract, and retired stale context/topology host aliases now owned by Harn.
- Unify external skill/command ingestion: `.claude/commands/*.md` are now discovered alongside `.burin/commands/*.md`, skill name collisions resolve consistently by precedence (project > user > bundled) so a project skill always shadows a same-named user or bundled skill, and user/project-authored skills (e.g. a custom `.claude/skills/deploy`) now surface to the model as one-line lazy cards — their full body is still loaded on demand via `load_skill`, never eagerly dumped into the prompt.

### Fixed

- Stuck-loop notices now distinguish advisory loops from terminal handoffs or
  stronger-model escalation (#2265).
- Concurrent agent processes that share one project root no longer lose
  `.harn/directory-metadata.json` writes: the learning-loop store now stages
  each save into a per-process, per-call temp file instead of a single fixed
  `directory-metadata.json.tmp`, so two `burin-headless` runs in the same
  project can't rename a rival's half-written temp into place (previously this
  dropped writes under same-project concurrency).
- Approval modal now shows the real tool name (`run`, `edit`, ...) instead of a generic "tool" label, reading the tool name from the canonical `toolCall.title` the current harn emits.
- Markdown tables no longer drift their right borders when a cell is truncated
  on a wide-glyph (CJK/emoji) boundary — the truncated cell is now padded back
  to its full column width so every row's `│` separators stay aligned.

## 0.3.0 — 2026-06-25

### Added

- Enforce per-mode tool allowlists at the runtime (architect/code/ask scope) (#812)
- Pipeline-bench harness + headless dispatcher table (#815).
- Headless TUI shell-outs now dispatch through Harn commands and Harn pipeline entrypoints instead of the Swift host (#825).
- @burin/cli npm package: postinstall fetches the platform harn from GitHub releases (sha256-verified, ~/.cache/burin/ caches, optional-dep offline fallback); bin shim wires bundled pipelines + providers.toml into the TUI process (#829).
- DebugOverlay perf panel: fps + p50/p95/p99 render times + heap sparkline + per-store mutation rate, gated on overlay open (#845)
- Esc-Esc walk-back: on idle + empty prompt, double-tap Esc dispatches session/truncate and prefills the composer with the prior turn's text for editing (#849)
- /fork and /side TUI surface for session branching (#850)
- Ctrl+F opens a transcript search overlay — live filter across user prompts, assistant text, tool-call summaries, and in-memory tool-result previews; arrow keys navigate, Enter jumps the transcript window to that turn, Esc closes (#851)
- /timeline session graph view (#853)
- /voice slash command scaffolding — local whisper.cpp + OpenAI Whisper API dispatcher, gated behind BURIN_TUI_VOICE_ENABLED=1 (#861)
- Inline diff peek in transcript (1-line summary, expandable) (#863)
- User-defined slash commands from .burin/commands/\*.md (#866)
- Harn process auto-recovery + reconnect supervisor: if `harn` crashes mid-session, the TUI respawns within 250 ms, replays the in-flight prompt, and tees stderr to `~/.burin/logs/harn-stderr.<session>.log`. After 3 crashes in 60 s the supervisor stops respawning and surfaces a diagnostic banner (`/restart-harn` retries) (#868).
- ScreenReaderAppLayout auto-detect (#871) — linear layout with [user]/[assistant]/[tool] landmarks, text-only Working… spinner, /accessibility on|off|auto persists to ~/.burin/config.json
- Central keybinding dispatch — TUI reads ~/.burin/keybindings.json (same file as the IDE), commands are remappable, conflicting overrides fail loudly at boot (#876)
- Kitty keyboard protocol support disambiguates Ctrl+I from Tab and parses modified key sequences in interactive TTYs (#882).
- Mouse scroll + click-to-focus in transcript (#883), opt-in via BURIN_TUI_MOUSE=1
- /harn-skills slash command browses the embedded canonical Harn skill corpus (harn skills list/get) — surfaces harn-language, harn-orchestration, harn-diagnostics, harn-providers, harn-tracing, harn-testing, harn-agent (#907)
- `/import-pack <path-or-url>` imports + runs a `.harnpack` bundle (local path or URL); trust prompt on first-seen signature key id (persisted to `~/.burin/harnpack-trust.json` 0600); Release receipt rendered in the transcript (#909)
- Declarative .burin/reminders/\*.toml reminder rules can feed Harn system reminders from project-local event patterns (#928).
- Render agent lifecycle pause, resume, and self-park tool calls as first-class transcript rows (#942)
- `burin subagents` headless verb set completed — `list`, `pause`, `resume`, `cancel`, `inspect`. Each routes through a dedicated `.harn` pipeline and wraps the corresponding `__host_worker_*` primitive; `--reason`, `--input` (JSON), and `--no-continue-transcript` flags are forwarded as documented in #944.
- Render Harn channel emit/match receipts in the TUI transcript (#962).
- Route running-turn Tab queue through Harn pending injects with replace/revoke controls (#1030)
- `burin path-metadata` headless verb set on Harn v0.8.31's path-scoped metadata primitives — `get <path>`, `set <path> --namespace NS --data '<json-object>'`, `entries`. Optional `--namespace NS` filter; optional `--kind dir` opt-in for hierarchical directory-scoped resolution. CLI-layer validation rejects missing positionals, missing flags, and unparseable / non-object `--data` JSON (#1035).
- Render runtime introspection tool calls with concise read-only transcript summaries (#1119).
- Show Harn catalog recommendation labels and provider caveats in the model picker (#1124).
- Add TUI workspace-anchor slash commands: `/roots`, `/add-root`, `/reanchor`, and `/fork-to-new-session` (#1153).
- Add `/judge step on|off|status`, judge model/rubric controls, inline step-judge decisions, and session cost accounting for Harn step judge (#1155).
- tui.mouseMode config-store setting persists mouse tracking across restarts (#1276).
- Long-running session heartbeat: while an autonomous run is active, the header now shows a pulsing liveness chip plus the age since the last observable agent activity (a streamed chunk, tool call, phase change, or usage update), so a quiet-but-working session is visibly distinguished from a hung one. The chip stays a calm dim "working" pulse during normal activity, flips to a "quiet 24s" caution once a lull passes ~20s, and escalates to a bold "quiet 2:10" warning past ~90s. It sits alongside the spend HUD and pace-cut-rule chip and is inert off-turn (#1284)
Added opt-in ACP WebSocket transport support for the Rust TUI and `burin-headless serve --transport acp-websocket`.
- Rust headless surface ports the harn-delegated subcommands to real implementations with parity to the Node path: `context`, `eval`, `keys`, `import`, `learn`, `librarian`, `pr-monitor`, `repo-hud`, `setup`, `teardown`, `path-metadata`, `subagents` (`harn run <pipeline> -- …` with the structured pipeline-input envelope) plus `repl`, `persona`, `merge-captain`, `agents` (direct `harn …`). The previously mislabeled `preflight` is confirmed real, and status/env/diagnose/check now drive the correct `harn run <pipeline>` path. `--print-json` output matches the Node `--json` contract (#1379).
- Rust TUI: `BURIN_*` env-var parity with the Node TUI — honor `BURIN_HOME`, `BURIN_TUI_CONFIG_DIR`, `BURIN_TUI_DEBUG`, and the `BURIN_NO_EMOJI` legacy alias; bucket-2 harn knobs (compaction/ctx/otel/...) pass through the in-process engine unchanged (#1424)
Rust TUI `/mcp` now renders Harn's MCP catalog through ACP, toggles catalog items by editing `~/.burin/mcp.json`, and forwards MCP auth URLs/callbacks to Harn without client-side MCP or OAuth logic.
- Added `/mcp add-http` support for BYO OAuth client IDs, secret references,
  and hidden client-secret entry without writing plaintext secrets to
  `mcp.json` (#1432).
- TUI approval prompts and transcript tool cards now show unified diff previews
  for file-mutating write/edit requests when the tool input carries patch
  content or enough file context to compute one (#1459).
- Rust headless surface ports the `channels` and `workflow` local subsystems off the not-yet-ported stub with parity to the Node path: `channels list|inspect` read the conversation transcript under `<project>/.burin/conversations/<id>.{json,ndjson}` and fold the channel emit/match receipts into the same per-channel summary the Node surface renders (`channels emit` delegates to `harn run -e emit_channel`); `workflow supervisor list|status|drain-dlq|replay|catchup` drives `harn orchestrator` directly. `attach`/`serve` (the local-agent-server HTTP/discovery subsystem) remain stubbed pending a Rust HTTP client (#1379).
- Evals: `./scripts/run-eval.sh` now runs through the Harn eval runner and Rust `burin-headless` binary directly, reusing the same scenarios, N-trials, model selection, telemetry, fixtures, grading, and benchmark gates without the retired Node TUI eval seam.
`/plan --review` now runs a complementary model review before submitting the edited markdown plan.
- Add an opt-in structural / syntax-aware diff overlay to the review pane: diff bodies can be syntax-highlighted with difftastic-style intra-line token emphasis so reformat/rename/value-tweak edits read as the few tokens that actually changed; the flat line diff stays the default, the apply/stage path is unchanged, and the overlay degrades silently to the line diff when no grammar matches the file (#1506)
Rust TUI code blocks and review diffs now show Unicode-safe source line gutters.
Added `/gui open` and `burin-headless gui open` to emit a Burin Code GUI handoff link for the current TUI session, with optional file, cursor, and selection context.
- `/context-profile` (alias `/profile`) shows which project context profiles are active, why each matched, the skills/tools they pre-arm, MCP-preset readiness, and the prompt-token saving versus the always-on catalog. Profiles now auto-activate from the real workspace signals, scoped so a bare folder adds zero prompt tokens.
- Rust TUI `/subagents` now renders live Harn subagent state, supports pause/resume/cancel/graceful-stop commands, and stages parent/user takeover from typed handoff summaries.
Add `burin-headless triage --feed <json>` for PR and issue triage feed reports.
- Wire /import-pack and headless import-pack to the shared Harn harnpack preview, trust, run, and receipt flow.
- Add a `/connectors` command that surfaces connector health and setup steps via the Harn `harn connect status`/`setup-plan` JSON contract (#1724)
- Add cross-process single-flight refresh to the provider credential store so multiple Burin IDE instances sharing it never present the same rotating OAuth refresh token concurrently (the local analogue of the hosted service's single-flight refresh). `ProviderCredentialStore::refresh_single_flight` takes a sidecar file lock (`std::fs::File::lock`), re-checks staleness inside the lock, and refreshes at most once (#1746)
- Add Gemma 4 to the provider overlay (#1789): the on-device 12B via Ollama (`gemma4:12b-mlx` Apple Silicon, plus `-nvfp4`/`-mxfp8`; text-only at 128K, so image tasks stay on the 26b/31b builds), and direct Gemini API routes for the multimodal 26B/31B (`gemini-gemma4-26b`/`-31b`, keyed by the `models/` REST resource name) alongside the existing `or-gemma4*` OpenRouter aliases
- Added `/goal` to set, show, and clear a persistent session goal with an optional verifier (#2017).
- Post-turn edit review pane, reachable via `/review` (#2218): a two-pane
  file-list + per-hunk diff overlay populated from the turn's successful edit
  tool calls, with keyboard navigation (←/→ file, ↑/↓ hunk, Space marks a hunk
  for revert, `a` clears marks, PgUp/PgDn scrolls) and a turn-end notice when
  the agent edited files. Marks are viewing state; acting on them on disk is
  tracked in #2230.
- project-local .burin/commands/*.md custom slash commands
- ! prefix runs a shell command and pipes output into the conversation
- `/skill run <name> [args...]` now submits the resolved SKILL.md body as a prompt turn, and `/skill create <name>` scaffolds project skills under `.claude/skills/` (#2224).
- Added a default-OFF `agent.paired_reasoning_nudge` experiment flag: when enabled it injects one concise "weigh the next-best alternative before a consequential edit/run, and keep the deliberation private" directive into the editing-agent system prompt. Single-pass (no extra per-turn cleanup LLM call); byte-identical to today when off. Meant for A/B on the eval meter, not a convergence claim.
- Add a per-commit/PR authorship toggle to Source Control: author as yourself with the Burin agent recorded as a `Co-Authored-By` trailer, or let the agent author the commit directly. The choice persists per-repo in `.burin/author-mode.toml` and is rendered from the RFC 8693 actor chain by Harn's `std/disclosure` — no trailer assembly happens in Swift (#2405).
- "Connect all" bulk-authorizes every OAuth MCP server that isn't connected, and each server now shows its "logged in as …" identity once connected (#2408)
- Surface runtime advisories and the SMART-TIMEOUT pace cut rule in the TUI: harness-injected `<runtime_feedback>` blocks (pace_check, decisive_write, required_tool_nudge) now render as a distinct "runtime advisory" badge set apart from operator and model text, and a header pace chip shows the live cut rule state (extending — progressing / pace-check / cut) when smart_timeout is armed (#2688)
Reach the syntax-aware structural diff overlay in the `/review` pane: press `s` while the pane is focused, or run `/review structural`, to toggle the difftastic-style token coloring (the header shows a `structural` tag when on).
- `/copy` gains richer transcript selection: `/copy all` copies the whole role-labeled conversation transcript, `/copy code [<n>]` copies fenced code blocks from the latest assistant message, and `/copy user [<target>]` copies a user message (mirroring `/copy assistant`). This completes the `/copy` parity row (#2231).
- `/subagents` interactive TUI panel plus top-level `burin subagents ...` CLI convenience commands for listing, pausing, resuming, cancelling, opening transcript references, and inspecting subagent conditions (#944).
- Add /channels and burin channels views for channel receipts, batches, and debug emits (#962).
- Show hosted channel audit records in the /channels inspector (#962).
- Add /hud controls and Project HUD preview diagnostics for repo context enrichment.
- Add /model set tool-format native|text|off to override Harn runtime tool mode with catalog-parity warnings.
- Add remote ACP attach support in the TUI via burin attach --remote and /attach, with websocket/streamable-http transport.
- `/chats` and `/history` slash command aliases for `/sessions` — discoverable verbs for "open the resume-conversation picker"
- `/skill-catalog` (and the IDE Skills tab) now also discover the cross-tool agentskills.io roots (`<project>/.agents/skills/`, `~/.agents/skills/`) and OpenCode's user-global skills root (`~/.config/opencode/skills/`) — install skills with any compatible agent and they show up in Burin without symlinks.
- `/server [status|start|stop|list|use <profile>]` slash command — runs the Burin backend (`server/`) from the TUI. Profiles live in the shared `~/.burin/backend-profiles.json` (the same file the macOS IDE reads), seeded with a managed `local` profile (Docker Postgres + drizzle migrations + `npm run dev:server`, supervised with a `~/.burin/backend.pid` and `/health` probe) and a remote `render` profile that just points clients at the deployed API. `start` brings the local stack up; `use <profile>` switches the active backend for every surface.
- burin serve now advertises local live-attach metadata and writes project-local discovery for URL-less burin attach.
- Add a deterministic capability-tier warm-up gated by `BURIN_EVAL_CAPABILITY_TIER` (`t0` default = unchanged): at `t1`/`t2` the engine pre-warms the code index at startup so the first `lookup`/`scan` hits a built index instead of paying a mid-turn rebuild stall.
- Composer: Ctrl+G opens the buffer in $VISUAL/$EDITOR (fallback vi/notepad); saved contents replace the buffer
- Composer: `!cmd` runs a shell command in projectRoot (gated by permission policy); `!!` reruns; output wraps into the composer for the next turn
- Ctrl+O copies the last assistant message; `/copy <tool-call-id>` copies stored tool output or a spool path.
- New Rust `burin-dev` dev-service TUI (`crates/burin-tui/dev/`) replacing the
  former TypeScript/Ink `server/tools/dev-tui.tsx`. It supervises the local dev
  services (database, migrations, API server, website) with dependency-gated
  ordered startup, live log tailing, and start/stop/restart/clear controls.
Added `/env commands` and `burin-headless env commands` to list setup, test, and service commands from the active environment profile with exact TUI run hints.
Added `/env profile doctor` and `burin-headless env profile doctor` to validate saved environment profiles without writing files.
Dynamic slash commands contributed by installed extensions (loaded from ~/.burin/extensions).
Claude Fable 5 (`claude-fable-5`, GA 2026-06-09) in the model catalog: overlay entry
($10/$50 per MTok, 1M context, adaptive-only thinking, no fast mode), a `fable` alias, and a
generator baseline correction that mirrors the Opus 4.8 request surface (adaptive thinking,
no assistant prefill, tool search) until `.harn-version` picks up native `claude-fable-*`
capability rules (burin-labs/harn#3216). The `opus` alias and auto-escalation stay on
Opus 4.8 — Fable is a tier above Opus, not a successor.
- Feedback-log capture for TUI dogfooding sessions. Four entry surfaces — `burin feedback` standalone subcommand (separate error boundary), `/feedback [kind] <text>` slash command (also injects to the running agent), Ctrl+K hotkey modal, and `--feedback-tracker` startup hint — all write timestamped JSONL entries to `<projectRoot>/.burin/conversations/<sessionId>.feedback.jsonl` next to the existing transcript files. Entries carry a logical snapshot of recent messages + status + pending tool calls and (on macOS, opportunistically) a full-screen PNG. The standalone REPL works through a TUI crash or hang because it has no IPC dependency on the running TUI process. Ships with the `.claude/skills/analyze-burin-feedback` skill for follow-up analysis.
- New `/flags` command shows the resolved Workbench feature-flag variants (server `~/.burin/flags.json` cache plus the `flags.local.json` dev overlay) and the source each one resolved from; `/flags <key>` resolves a single key. The TUI now reads the same flag cache as the Swift app and Harn pipelines via the shared `burin-feature-flags` client, with zero divergence.
- `/flags set <key> <value>`, `/flags unset <key>`, and `/flags clear` now write local dev overrides to `~/.burin/flags.local.json` directly, so toggling a feature flag for dogfooding no longer means hand-editing JSON
- GFM tables in assistant messages now render as a real grid (column-aligned, divider row, optional `:--`/`:-:`/`--:` alignment) instead of collapsing into a single wrapped paragraph
- Wire the optional on-device neural prompt-injection classifier (`harn-guard`) into the engine: with the off-by-default `guard-neural` build feature, a model downloaded via `harn guard install` supersedes the built-in heuristic the first time a `local-ml` policy scores untrusted content. The default build links no model runtime.
- Add /guard command for prompt-injection guard mode and local guard model management.
- Vendor Harn's Baseten/provider-catalog refresh and expose observed model serving performance plus rate-limit metadata through Burin catalog surfaces.
- Heading hierarchy: h1 gets a top margin + underline rule, h1/h2 render in the accent color, h3+ stay bold-text — easier to scan multi-section responses
- `burin-headless agent`/`scan` now preflight the local llama.cpp server when the resolved model is on the `llamacpp` provider (the headless default). If `:8001` is unreachable it fails fast with an actionable message (start `scripts/local-llama-qwen36.sh`, or pass `--model devstral-small-2`) instead of a low-level connection error mid-turn. Set `BURIN_AUTO_START_LLAMACPP=1` to opt into auto-starting it. The resolved model is never swapped, so eval results always reflect the requested model.
- `burin-headless agent` JSON and saved conversation artifacts now include `llm_call_attempts` / `llmCallAttempts` so streamed provider calls that time out before a completed iteration are distinguishable from runs that never reached the model.
The `burin-headless` `agent` `--print-json` envelope now includes a per-run `usage` object (`input_tokens`, `output_tokens`, `cache_read_tokens`, `cache_write_tokens`, `cost_usd`, `llm_calls`, `wall_clock_ms`, `ttft_ms`), sourced from the run's own in-loop accounting so operators and the eval harness no longer reconstruct usage from the shared `.harn/events.sqlite`.
- Add OpenRouter Kimi K2.7 Code to the Burin model catalog.
- A message submitted while a turn is in flight is no longer dropped: it now
  steers the running agent through ACP `session/inject` (`mode: "steer"`), so
  the agent picks it up at the next tool/iteration break-point instead of
  ignoring it. The message renders chronologically in the transcript. Esc still
  hard-interrupts the turn (`session/cancel`); steering is the soft redirect.
- Nested bullet/ordered lists preserve source indent (2-space cadence) and dim the bullet glyph for nested levels
- OpenTelemetry export pass-through: set `BURIN_OTEL_ENABLED=1` plus `BURIN_OTEL_ENDPOINT` (or `HARN_OTEL_ENDPOINT` directly) to ship Harn-side spans to a local OTLP collector. Optional `BURIN_OTEL_SERVICE_NAME` defaults to `burin-tui`.
- Added current Qwen 3.7, KAT-Coder-Pro V2, Step 3.7 Flash,
  Together GLM 5.1, and Together MiniMax M2.7 provider catalog routes, and
  refreshed Together/OpenRouter DeepSeek pricing metadata.
- Add `/sync` to back up & restore your settings (keybindings, MCP config, backend profiles) to your Burin account — opt-in (`/sync enable`) and Plus-gated, sharing the same account and config as the IDE
- Render Harn transcript projection audit rows in the TUI and preserve their metadata in saved sessions.
- The tool-approval modal now surfaces prompt-injection security context from harn: the lethal-trifecta confirmation reason (why an otherwise-auto call is held), a rug-pull warning when an MCP server changed a tool's description since you approved it, and the full model-visible tool description so you review the same text the model read.
- Session summary now shows total LLM and tool wall time, derived from per-call durationMs and finish-toolCall mutations
- Rust TUI `/portal [open|status|stop]` now checks, starts, and stops the
  Burin Workbench portal and renders a clickable current-session link when
  supported by the terminal.
- `/admin [status|enable <token>|disable|flags]` slash command — manages the local-trusted admin unlock. `enable` writes the token to `~/.burin/admin.token` (mode 0600), `disable` clears it, `flags` enumerates the current feature-flag overlay with source attribution (server cache / local override / default). Server-side `users.role` still authoritatively gates network-side admin surfaces.
- `/prompts [list|show <id>|path <id>|edit <id>]` slash command — read-only catalog over every bundled `.harn.prompt` file (oneshot / mode / partials / partials/lang / evaluator). `edit` forks `$VISUAL` ≫ `$EDITOR` ≫ `vi`/`notepad`; daemon file watcher invalidates Harn template cache on save.
- `/analyze-feedback [sessionId]` slash command — surfaces the `<id>.ndjson` / `<id>.feedback.jsonl` / `<id>.json` paths and the relevant `analyze-burin-feedback` SKILL.md from the unified catalog so the user can dispatch the analysis flow against the current (or any explicit) session.
- `/usage [today|7d|30d|all]` now reads the per-project `<project>/.burin/usage.ndjson` store and reports provider/model rollups for calls, input/output tokens, cache tokens, and cost. `/usage` and `/usage current` keep the live current-session fallback; headless engine turns can append to the same store with `BURIN_HEADLESS_USAGE_STORE=1`.
- `/skill-catalog [list|show <id>|path <id>]` slash command — unified read of every skill source on disk: Burin builtins, Claude Code skills under `<project>/.claude/skills/` and `~/.claude/skills/`, plus user-authored Burin skills under `.burin/skills/` in both locations. Same on-disk layout the Swift `SkillCatalogService` consumes for the IDE Skills tab.
`burin-headless agent` now produces the smart-escalation target (`smart_model` / `smart_provider` / `smart_tool_format`) so the within-run cheap→frontier verification-escalation ladder fires under evals, not just in the GUI. Active only when the ladder is enabled (`--flag agent.stop_policy=escalate_single` or `BURIN_SMART_ESCALATION`); the target is resolved from the bundled provider catalog (catalog-ranked next-stronger keyed model) or pinned via `--smart-model` / `--smart-provider` / `--smart-tool-format` (and the matching `BURIN_SMART_*` env vars). Default-off — leaves the pure-cheap baseline unchanged.
- `/context breakdown` subcommand — heuristic per-section view of the current LLM context budget (system prompt, skills, MCP servers, conversation, other). Estimates derive from existing state stores; future ACP signals can refine without changing the surface. Companion to the new IDE Context view.
- Support custom /compact instructions across TUI and headless runs.
- surface drain decisions in the TUI transcript and /subagents drain inspector
- Surface HARN-CAT-NNN diagnostic codes and repair safety classes in LSP warning summaries
- Surface Harn tool-mode parity recommendations in the TUI model picker and warn before text-tool overrides.
Added `/env sync` and headless `env sync` commands for inspecting, editing, refreshing, and validating `.worktreesync.toml`.
- `/restore <call-id|last> mode=files|convo|both` — three-mode rollback. `files` (default) reverts the workspace edits from a tool call (unchanged behavior); `convo` rewinds the conversation off the turn that produced the call without touching files; `both` does each. Orchestrates the existing `session/restore_tool_call` + `session/truncate` primitives, so files-only leaves the transcript untouched and vice-versa. The documented `--mode <value>` spelling is accepted as an alias.
Added a loop-level token-spend safety guardrail that stops a run whose cumulative input tokens balloon past a cap without making progress, rendered in the transcript with a distinct "token cap" advisory badge. This prevents a single non-converging run from silently burning multi-million tokens (which times out or rate-caps providers); it is on by default and tunable via the `agent.token_runaway_guard` flag.
Added `/env lifecycle edit` and `/env profile edit|path` so the TUI can open worktree setup/teardown and environment-profile files in `$VISUAL` or `$EDITOR`, then validate the edited result.
- `/worktree-prune` (alias `/disk-doctor`) lists git worktrees with reclaim status (active/dirty/unpushed/clean/merged-or-abandoned, age, on-disk size), surfaces total + reclaimable disk usage, and safely prunes the disposable ones. Dry-run by default; pass `--apply` to remove. Hard guards never touch the main checkout, the current worktree, in-use trees, or anything with uncommitted/unpushed work or younger than the age floor (`--min-age <minutes>`, default 60).
- Added `/env lifecycle` commands for inspecting, initializing, refreshing, and running worktree setup/teardown hooks from the TUI and headless surfaces.

### Changed

- Transcript rendering now windows long conversations with Ctrl+Up/Ctrl+Down scrollback (#840).
- Coalesce streaming token deltas into ~30fps frames (#841)
- Tool-result paging: spool >256 KiB to disk, render head+tail, /expand opens $PAGER (#843)
- Tab-queue vs Enter-steer in-flight input (#848)
- `/restore <call-id>` per-tool-call undo via Harn hostlib FS snapshots (#852)
- Mid-session /model swap without context loss (#854)
- Scroll-to-message anchors + Ctrl+Up/Down navigation (#856)
- @-mention chips with ACP resource/resource_link serialization (#857)
- Composer: large pastes (≥1000 lines or ≥32 KiB; tunable via `BURIN_TUI_LARGE_PASTE_THRESHOLD_LINES`) collapse to a `[ pasted #pb-N: 4127 lines, 142 KB ]` chip backed by a spool file at `<project>/.burin/composer-paste/<id>.txt`. Submit ships the spool body inline as an ACP `resource` block with a `file://` URI so the pipeline can either consume the text or re-fetch lazily. `/show-paste [<chip-id>]` opens the spool in `$PAGER` (default: latest). Backspacing the chip reaps the spool; stale spools from prior sessions are swept at TUI startup (#858).
- Review pane diffs now open to a bounded file list, with o/O hunk folding controls (#862).
- Stage-before-apply sandbox mode (apply_mode + /apply + /discard-staged) (#865)
- Shared Zod-schema slash-command argument parser (#867)
- Thinking indicator now shows clock elapsed time, escalates long-run cancel hints, and opens status detail on Ctrl+I where terminals report it distinctly (#869).
- Lock down Ctrl+D to DebugOverlay-toggle only — never EOF / exit / discard. Policy doc at docs/tui/keybinding-policy.md + lint test enforces single owner (#870)
- Split state/conversation-store.ts (1505 LOC) into focused message-store, tool-call-store, ui-state-store + conversation-glue.ts (#874)
- Tool-call transcript rows now skip re-rendering on every spinner tick once they complete, smoothing scrollback during long streams (#875).
- shared `Modal` chrome adopted by ModelPicker / SessionsPicker / ApprovalPrompt / FileMentionPicker / SlashCommandMenu, and `approval-preview.ts` merged into `tool-summary.ts` so one summarizer feeds every surface (#877 #878)
- Strict Zod schemas at bridge/host boundaries (no remaining any) (#879)
- Trim local-agent-server + harn-host-server via per-method handler extraction (#881)
- Migrate host-originated system context injection from `sendSessionInput` (user-role) to `sendReminder` (system_reminder lifecycle, harn#1816); reminders are routed to a distinct render lane (debug ring for now; polished UI lands in #927) so they no longer surface as fake user/assistant messages (#923)
- Render Harn system_reminder events on their own transcript lane with dedupe_key replacement — hook stdout, ContextDigest nudges, and memory recalls now surface with a dim '↳ reminder' prefix instead of falling into the debug ring (closes #927)
- Project-local MCP servers, slash commands, skills, and workspace permission policies now stay disabled until the workspace is trusted (#1145).
- Resume notice classifies snapshot/legacy local conversations vs live Harn-attached sessions (#1201).
- Provider catalog data is vendored exactly once: `ProviderRegistry` decodes the bundled `provider-catalog.json` resource (the same artifact the Rust TUI reads) instead of a 12.3 kLOC generated Swift string literal; the generated Swift binding now carries only the Codable schema types, the duplicate staged `.swift`/`.ts` catalog copies are no longer committed or shipped in the app bundle, and the obsolete Fable 5 baseline correction (a no-op since the Harn pin gained native `claude-fable-*` rules) is removed (#1338)
- Streaming transcript updates now coalesce bursty Rust TUI render frames to reduce terminal repaint work while preserving immediate final-turn paints (#1369).
- Rust TUI composer now supports bracketed large-paste chips, inline slash-command and file-mention menus, file attachment prompt blocks, and `$EDITOR` handoff.
- The `burin` CLI is now the Rust/ratatui TUI: the default `burin` binary ships the cross-compiled Rust binary (harn linked in-process), replacing the deleted Node/Ink `tui/` surface (#1381).
- The Rust TUI now delegates composer editing to `tui-textarea`, uses `arboard`
  for clipboard writes, and relies on maintained terminal capability crates for
  live color and hyperlink detection (#1409).
- Rust TUI filesystem search and command execution now route through Harn hostlib instead of the TUI host adapter (#1420).
MCP config readers now use Harn's canonical `mcpServers` key across Burin surfaces.
- TUI changelog now uses towncrier-style `changelog.d/` fragments instead of a hand-edited `## Unreleased` block — each change drops its own `changelog.d/<id>.<category>.md` file, killing the `## Unreleased` merge-conflict class. `npm run tui:changelog` writes a fragment; `npm run tui:bump` folds them into a dated section and deletes them.
`/plan <task>` now opens an editable markdown plan in `$EDITOR`, saves the plan locally, and executes the edited markdown.
- Rust TUI overlays now use live changelog/search/feedback data, and `/feedback`, `/good`, and `/bad` write session feedback JSONL for the portal (#1559).
CI: the harn-linked git auth (token mint + isolated `GIT_CONFIG_GLOBAL` rewrite) is now a shared `.github/actions/harn-linked-git-auth` composite action, and `release.yml`/`ci-prewarm.yml` reuse the common `_runner-availability.yml` detection instead of inlined copies — removing duplication and the inline copies' missing idle-runner filter.
Drive the Rust TUI timeline and channels overlays from Harn session timeline data, with saved conversation files kept as an offline channel fallback.
- Routed TUI chrome colors through shared palette roles and added a guard against named ratatui color literals outside palette/termcap definitions (#1782).
- The macOS app bundle now ships one Harn multicall binary with relative
  `harn-dap` and `harn-lsp` symlinks instead of three full runtime copies
  (#1783).
- Migrate harn JSON consumption to canonical JsonEnvelope (harn#1796) + NDJSON stream (harn#1810)
Consolidated platform home-directory and PATH-separator resolution behind a single canonical `LSPClient.PlatformEnvironment` seam, removing a duplicated private copy in `ProcessLaunchEnvironment`. The public `BurinPlatformPaths` API is unchanged.
- Show cloud-equivalent cost and savings for local or unpriced eval routes that map to a priced hosted catalog equivalent.
- **Slash-command identity is now generated from one cross-surface catalog.**
  The TUI command table (names, aliases,
  summaries, categories, usage, partial-status notes) and the IDE's default
  command set are both projected from `spec/slash-command-catalog.json` by
  `npm run codegen:commands`, with a lint drift gate. `/help` and picker
  output are unchanged; adding a command is now a one-file catalog edit.
- `/apply` in live mode now executes the latest plan-mode plan; staged mode
  continues to flush staged filesystem writes (#2219).
- **Local server workflow trigger observations.** `serve` discovery metadata and
  `/attach` now expose recent workflow trigger runs from the local Harn Agents
  API.
- TUI sessions now materialize environment-diagnosis facts and show startup
  warnings for dirty checkouts or likely wrong workspace roots (#2269).
Use Harn run-view projections for saved-session inspection.
- Enforce that legacy local conversation snapshots stay display-only after resume: messages stamped `restoredFrom: legacy` continue to render in the transcript but are dropped from the prompt context shipped to the Harn bridge, so stale `.burin/conversations` history can never silently re-poison a live attached session (#1201 criterion 2).
Running tool-call rows now show bounded in-progress output previews without spooling transient progress frames.
Spooled tool outputs can now be opened from `/expand open <target>` without copying or inlining the full payload.
Expanded tool-call rows now stay pinned in the transcript until `/expand none` collapses them.
Interactive `/approve` now sets the live session approval mode and routes future permission requests through the shared permission-policy evaluator.
- `/attach` in the interactive Rust TUI now reuses the shared local Agents API
  attach client to inspect running servers and submit task envelopes instead of
  falling through to the delegated fallback (#1560).
Added a matrix guardrail for Rust TUI slash commands that are still intentionally not backed by the interactive app.
Allow `/copy assistant` to copy the latest assistant response while preserving existing tool-output copy targets.
- `/keys`, headless `keys`, and Harn `credentials.*` now share the real Rust
  provider credential store instead of a delegated credential shim; credential
  writes use `--from-env` so secret values stay out of process argv (#1560).
Interactive `/discard-staged` now sends Harn ACP `session/fs_discard_staged`
for all pending staged filesystem writes, or selected paths, using the same
session-scoped staged-FS path semantics as `/apply`.
- `/fork-to-new-session` now forks the active Harn session, switches the TUI to the forked session, and re-anchors it through the live workspace-anchor ACP path.
- `/inbox` now renders workflow notifications from the shared local workflow
  supervisor state instead of hitting the generic not-wired fallback (#1560).
Wire `/lsp` and `/llama-server` to real shared TUI command backends.
Wire `/memory` to the shared `.burin/memories` profile-bulletin store for list, add, review, prompt-preview, and forget actions.
- `/persona` and `/merge-captain` in the Rust TUI now invoke the same native
  Harn command argument mappings as headless instead of falling through to the
  generic command placeholder (#1560).
Wire the Rust TUI `/ollama` command to shared local Ollama status, list, running-model, and unload helpers.
- `/restart-harn` now restarts the interactive TUI's owned in-process Harn
  supervisor and reloads the active session instead of falling through to the
  generic delegated-command fallback (#1560).
Wire `/restore` to Harn per-tool-call filesystem snapshot rollback.
Rust TUI `/language`, `/hud`, and `/judge` now persist shared Harn runtime settings and headless runs inherit them at startup.
Wire `/session resume` to the live saved-session load path used by the sessions picker.
- Share workflow-supervisor and saved-session command runners between the Rust TUI and `burin-headless`; `/workflows` now uses the real Harn orchestrator workflow-center path, `/workflow supervisor ...` reuses the same runner, and `/session list|inspect` reads the same saved conversation catalog as headless (`#1560`).
Clarified that `/show-paste` previews coalesced composer paste chips while pager handoff remains future work.
Wire `/skill list` and `/skill show` to the shared SKILL.md catalog instead of the generic Rust TUI fallback.
- `/skills` now toggles automatic SKILL.md injection in the Rust TUI, and regular/headless engine turns share the same `project.skills` host catalog backing (#1560).
Wire `/apply-mode` and staged `/apply` to Harn staged-fs ACP controls.
- `/usage` in the Rust TUI now reports live current-session token, call, cost,
  and spend-cap counters instead of falling through to the generic command
  placeholder (#1560).
- `/roots`, `/add-root`, and `/reanchor` now share the Harn workspace-anchor primitives in the Rust TUI instead of falling through to the generic not-wired handler (#1560, #1131, #1132, #1133).
- `/peek` now pins a **persistent** inline diff that survives transcript
  scrolling and re-renders, rather than printing a one-shot notice. `/peek none`
  collapses every pinned peek, `/peek open` hands a very large diff to your
  pager (the same spool/open seam as `/expand open` and `/show-paste`), and
  `/peek full|compact` still print a one-shot notice. This completes the TUI
  `/peek` and `/expand` halves of the #2231 residual matrix, so both cells flip
  from partial to supported.
Wire `/voice` to real recorder and Whisper capability diagnostics instead of the generic Rust TUI fallback.
Wire `/harn-skills` to the canonical `harn skills list/get` corpus in the Rust TUI.
- `feedback_injected` agent events are rendered with `formatFeedbackInjectedEvent` so user-driven feedback (`/feedback`, `/good`, `/bad`, Ctrl+K modal) is labelled "feedback ✓ — text" / "feedback ✗ — text" / "feedback (kind) — text" instead of the previous double-wrapped "judge nudged (user_feedback_note): User feedback note (note): text". Step-judge nudges and other agent-internal feedback channels keep the "Judge nudged" wording.
- Bound activeToolCalls + tool-result memory (LRU spool to .burin/tool-results/)
- Agent run can launch small batches of independent verification commands in one call.
- Capability-aware TUI color profiles down-sample theme colors for 256-color, ANSI-16, and mono terminals.
- DRY: feedback snapshot construction collapsed into `buildSnapshotFromActiveStores` so the slash command and hotkey modal callsites share one implementation.
- Headless eval runs can now inherit Harn-enforced spend caps and stop cleanly
  when the cap is exhausted.
- Eval runner help and provider readiness checks now derive provider aliases and
  API-key hints from Harn's generated provider catalog.
- Fix workspace path safety, config persistence, and private local artifacts
- Generated context digests now load from manifest artifacts instead of loose markdown files.
Update the Rust TUI Harn runtime pin to v0.8.55.
- TUI changelog authoring and bump commands now run through Harn scripts.
Rust TUI model selection now consumes provider-catalog variants, so `/model local` and the unattended default follow Harn's catalog-owned local route instead of a Rust-side provider constant.
- **Rust TUI `/model <selector>` now uses the Harn provider catalog.**
  Direct model changes resolve the same catalog aliases, API-key requirements,
  Harn session pin, and provider/model env contract as the interactive picker.
- Model picker `[t]` cycles the tool-format override for the highlighted model (default → native → text → default), persisting through `setModelRuntimeSettings`. Lets users flip text/native inline when the catalog parity warning fires (e.g. on `together:gemma3n`), without exiting the picker.
- Model picker shows a position indicator ("X of N models · provider Y of M"), tightens the visible window from 12 to 8 rows, and trims the detail panel so the highlighted row no longer scrolls off the terminal viewport for selections deep in long catalogs (the "selection disappears below kimi" bug).
- Model swap notices now land in the transcript via `addShellResultMessage` (matching `/restore` / `/import-pack`) so a "Switched model to X" line scrolls with the conversation history instead of staying pinned at the bottom of the screen while later turns push it visually-detached from the moment of the swap.
- `/permissions` and `/approvals` now run through the same shared local policy
  engine in the interactive Rust TUI and `burin-headless`, removing another
  delegated slash-command placeholder.
- Repo tooling moved from npm to pnpm: CI install jobs, the server Dockerfile,
  dev-setup scripts, the husky pre-commit hook, root and per-package scripts,
  and the developer docs now use pnpm. The published `@burin/cli` package and
  its release/smoke jobs stay on npm.
- Consolidated the managed backend and Workbench portal onto one shared process-supervision module (PID file, detached `npm` spawn, `/health` probe, and cross-platform stop), removing duplicated logic with no behavior change.
- Prompt-input mode chip is wrapped in `[ ]` (e.g. `[ask]`) so the mode is unambiguous when glanced at
- Provider health diagnostics now derive credential probes from Harn's generated
  provider catalog and recommend `--from-env` credential writes.
- Removed the boot-time "Continue last conversation? y/N" prompt and its "Started a new conversation" notice. The previous session is still one keystroke away via `/chats`, `/history`, or `/sessions`
- Shift+Tab mode cycle now flashes a notice ("Mode switched to ask (Shift+Tab to cycle)") so accidental mode changes are visible
- `/show-paste` now spools the full composer paste to `.burin/composer-pastes/`
  and opens it in your pager/opener (the same seam as `/expand open`) instead of
  only printing a bounded inline preview; `/show-paste preview` keeps the inline
  preview. This closes the TUI half of the #2231 `/show-paste` residual, so the
  cross-surface matrix cell flips from partial to supported.
- Split the TUI core action dispatch into focused submodules (no behavior change)
- Split the TUI app command surface into focused submodules (no behavior change)
- Split the TUI markdown renderer into focused submodules (no behavior change)
- Split the TUI overlay-data builders into focused submodules (no behavior change)
- startup banner reframed to make clear Harn (not the TUI wrapper) inlines memories, skill cards, and learning into every turn — pairs with `/context` for full provenance
Track inline suggestion usage separately in TUI cost summaries.
- "Thought for Xs." now renders directly under the "▎ ness" header (with the rest of the assistant's body) instead of stranded between the user turn and the assistant header
- Rust TUI `/admin` now reports, enables, and disables local admin mode through
  the real local token-file surface without accepting inline token values.
Show real prompt-template and skill catalogs in the Rust TUI `/prompts` and `/skill-catalog` overlays instead of placeholder panes.
The `/channels` overlay now renders saved channel emit/match receipts from the same catalog used by `burin channels`.
- The Rust TUI `/debug` and `/timeline` overlays now render live session, request, cache, MCP, and event-store diagnostics instead of placeholder debug notices.
- The TUI running header now shows elapsed turn time and the current compact
  phase/tool label while the agent is working.

### Fixed

- The sandbox pipelines read-root now honors `BURIN_PIPELINE_DIR` / `BURIN_PIPELINE` (same precedence as pipeline selection), so a `burin-headless` binary built in one worktree can run a pipeline tree from another without a spurious `tool_rejected` sandbox violation reading the grounding partial (#129).
- /context now shows pending/running/failed maintenance counts; /context retry re-enqueues failed entries with a 3-attempt cap (#803)
- Conversation session persistence now writes append-only async NDJSON logs instead of rewriting the whole session on the prompt path (#844).
- Stop sending unsupported reminder source metadata in session/remind payloads; Harn derives reminder source after validation (#923).
- Render canonical reminder_emitted ACP updates with metadata in the TUI reminder lane (#927)
- MCP client status and HTTP proxying now use Harn-generated RC protocol metadata, discovery, and headers (#1117).
- Scope remembered unsigned .harnpack trust overrides to each bundle id (#1152).
- Keep local snapshot histories out of live Harn prompt context and label session history provenance across TUI resume surfaces (#1201).
- Add Rust-surface acceptance coverage for long-turn heartbeat liveness: a heartbeat-fed 30-minute turn stays alive past a fixed timeout, and heartbeat loss trips the inactivity window (#1287).
Rust TUI tool-result rendering now spools oversized full outputs to `.burin/tool-results/` while keeping a compact transcript preview.
- Removed the leftover Rust TUI credential-file path from the deleted Node credential store and added a guardrail against macOS credential CLI writes.
- `/accessibility on|off|auto` now works in the Rust TUI, persists
  `tui.accessibilityMode`, and switches the screen-reader layout without
  restarting (#1423).
- Adopt harn v0.8.52 canonical ACP session/request_permission outcome (nested selected/cancelled envelope; #1438)
- Hardened the Rust TUI against the remaining adversarial-review findings:
  shared ACP startup response draining, clamped transcript scrolling, explicit
  headless flag rejection, reliable slash-command cancellation reporting, and
  wide-glyph composer cursor placement (#1443).
- Rust TUI transcript rows now use one sequence-ordered timeline, so tool calls
  and local notices render inline instead of drifting to the bottom or status
  bar only (#1464).
- **Bundled harn runtime re-pinned to v0.8.54.** Fixes a v0.8.53 TypeScript
  protocol-binding regression (an undefined `HarnExtensionMeta` type on
  `ACPPermissionToolCall._meta`) that broke type-checking across the TUI and
  server surfaces (#1522).
- Rust TUI/headless installs now carry the generated Harn provider catalog, and
  default model resolution derives from catalog defaults instead of a Rust alias
  constant (#1547).
Rust TUI sandboxed process turns can now resolve macOS developer toolchains, and local sandbox process presets/roots can be configured through `~/.burin/sandbox.json`.
Rust headless preflight now reports workspace-service readiness as structured JSON and degraded-mode diagnostics.
Preserve Rust TUI overlay identity for stats, subagents, channels, prompts, and skill catalog panes, replacing the generic placeholder with specific live or actionable panels.
- Wire /keys get to copy stored credentials safely and tighten Rust TUI command matrix coverage
- `/limit` now re-arms Harn's active `call_budget` through ACP
  `session/set_budget`, instead of only seeding the next session (#1561).
Implement `BURIN_TUI_ACP_TRACE` as a redacted bidirectional Rust TUI ACP transport trace.
- `/sessions` now lists persisted project conversations from `.burin/conversations`,
  pins the active session, skips unreadable files, and fails loudly when saved
  session attach is selected before ACP attach support lands (#1581).
- Rust TUI now caps resident tool-result previews with LRU eviction while preserving transcript rows and spool links.
Wire the Rust TUI sessions picker and `burin --continue <id>` startup path to Harn's
canonical `session/load` path, preserving active session state until loads are
accepted.
Clarified eval verifier cwd guidance and flagged synthetic benchmark roots like
`/testbed` in transcript analysis.
CI: the harn-linked git auth steps now write the GitHub App token rewrite to a job-scoped `GIT_CONFIG_GLOBAL` instead of the runner's shared `~/.gitconfig`, so a self-hosted runner no longer leaves an expired `insteadOf` token that breaks unrelated HTTPS git operations on the host.
- Non-picker TUI overlays now have explicit keyboard and snapshot regression
  coverage for their slash-command surfaces (#1682).
- Ollama model warmup now runs concurrently with Harn VM startup, so local
  agent turns no longer block first-token progress on the preflight preload.
- Refresh /subagents and /channels supervision overlays from live Harn worker/timeline updates and keep subagent cancel controls wired through Harn pipelines.
- `/review` can now apply accept/discard decisions on disk in staged and live filesystem modes (#2230).
- Headless/TUI host now serves runtime.read_resource from the resolved pipelines root (honoring BURIN_PIPELINE_DIR), so the bundled language catalog no longer resolves empty — fixing add_import splicing imports at line 1 above the file prologue (#2238)
- Edit tool: a byte-identical write (e.g. replace_symbol with the symbol's own source) now returns a corrective "[No-op edit]" error instead of a success verb, add_import is gated by the same syntax check as line-range edits and never inserts above a file prologue (shebang/`<?php`/declare/package/namespace) (#2238, #2239)
- Updated the bundled Harn runtime to v0.8.107 so rules search skips binary
  files instead of failing on non-UTF8 input, and Scala sealed-trait symbols
  remain discoverable through the scanner (#2257).
- MCP tool calls that hit an auth-required response now resume after authorization
  instead of failing the turn in the TUI/headless runtime (#2271).
- Rust TUI/headless sessions now serve `web_search`, `web_fetch`, and persisted
  MCP server runtime config from the host instead of hiding implemented
  capabilities as unavailable (#2589).
- Explicit target-file agent tasks now keep local text search available while
  still hiding broad workspace discovery and external tools (#2602).
Run web search and fetch host calls safely from headless and TUI async runtime contexts.
- Installed repo-local TUI wrappers now report missing source binaries/resources with reinstall guidance instead of shell exec errors.
- ACP trace logs now redact secret-shaped provider keys, bearer headers, and
  credential assignments before writing frames to disk (#2751).
Redact secret-shaped `!` command output before storing it in transcript notes or follow-up prompt context.
Headless `agent --timeout` now returns a structured `agent_timeout` JSON result
when an active turn exceeds the wall-clock limit, instead of relying only on
inactivity gaps.
`burin-headless env profile` / `env scan` now compute the deterministic repo environment profile natively (project type, lock files, and the language-derived test commands) instead of shelling out to a harn pipeline whose `env.*` host call had no bridge in the standalone subprocess. The native path also backs the eval best-of-N candidate selector, which previously had no project-own test command and silently fell through to the last candidate.
- PR monitor repairs now require a prepared managed worktree and matching PR head
  branch in both Swift and Rust hosts (#2892).
- Headless smart-escalation no longer auto-ranks a `native_unreliable` tool-caller (e.g. MiniMax-M3 on the corrupting `native` channel) as the escalation target when an equally-strong, proven-reliable model is available; if such a model is the only option, its reliable tool-call format is threaded instead of trusting `native`.
- Rust TUI: the standalone `burin-headless`/`burin-tui` binary now resolves its bundled agent pipeline by **install location** (a `pipelines/` tree shipped beside the binary, or the in-checkout `Sources/BurinCore/Resources/pipelines` discovered by walking up from `current_exe`) instead of project-relative, so it works when run inside ANY user repo, not just the burin-code checkout. `BURIN_PIPELINE` still overrides. The pipeline's `@partials/...` package refs resolve via the in-checkout `harn.toml` anchor (#1364 flip prereq). Note: running in a foreign workspace still requires the harn-side sandbox read-root API (tracked separately) before the agent loop can read its own partials.
Copying a spooled tool result now copies the saved output contents instead of the spool path.
Animated the Rust TUI running-state spinner at the same 80 ms cadence as the legacy TUI, while keeping screen-reader and no-emoji modes on stable text.
- `/show-paste` now previews coalesced composer paste chips from the Rust TUI instead of showing a placeholder notice (#1371).
- Rust TUI PRs now rely on the required CI harn-linked gate instead of also
  running the standalone advisory harn-linked lane, avoiding duplicate
  cache-heavy work on smaller runners; Rust TUI CI now caches cargo registry
  and git dependencies without restoring multi-GB target archives (#1459).
- Hide unsupported Rust TUI slash commands and remove dead keybindings from completion/help.
- Add hidden interactive /keys set credential entry
- `/roots`, `/add-root`, and `/reanchor` now talk to the live Harn ACP session
  instead of a one-shot pipeline, so workspace-anchor changes affect the active
  TUI session (#1560).
- The spend stop card's "Raise limit & continue" now re-arms harn's live `call_budget`, so a resubmit actually has headroom instead of immediately re-tripping the exhausted ceiling
- The managed backend (`server/`) and Workbench portal (`burin-portal/`) now launch with `pnpm` instead of `npm`, matching the repo's pinned package manager. Their own `predev`/`predev:server`/`db:setup` scripts already shell out to `pnpm`, so the previous `npm run …` launch silently required both package managers to be present; `/server start` and `/portal open` now work with pnpm alone.
- Bound in-process ACP shutdown so a stuck engine teardown cannot hang headless worker exits.
- Harden local admin/discovery file writes and validation.
- Fixed the H5 markdown heading color so it fades to the `subtle` palette role instead of reusing the H2 `info` color.
- Fixed `/subagents stop` recording a "parent takeover" reason by default; it now records "stop requested via TUI" when no `--reason` is given.
- Bug sweep: tighten `runtime.read_resource` path check (sibling directories that share a prefix with the pipeline root no longer leak), drop pending JSON-RPC entries when `session/prompt` times out (prevents unbounded growth across hung turns), clear the orphan SIGKILL timer in shell prefix runs, decode binary collab WS frames delivered as Node Buffer/Uint8Array, label assistant turns in conversation history as `assistant` instead of the placeholder `ness`, locate harn on PATH via `where` on Windows.
- Unify byte-size formatting and HTTP-endpoint parsing across the TUI
Headless eval now preflights the smart-escalation target provider's API key when smart-escalation is active. A missing/invalid escalation key (e.g. an explicit `--smart-provider` override that bypasses catalog key-ranking) is surfaced loudly at engine setup instead of failing fast mid-trial, where a silently-broken escalation could let a stale cheap-model turn masquerade as success (C13).
- CI: the Linux Swift runtime test runner (`scripts/run-linux-swift-runtime-tests.sh`) is now hardened against an intermittent bare `Terminated` failure that was blocking every open PR. Each XCTest case is launched in its own session (`setsid` when available) so a test that signals its own process group — e.g. anything exercising `kill(-pgid, …)` / process-tree teardown — can no longer escape upward to the shard runner or sideways to a sibling shard. If a shard's runner is nonetheless killed by a stray signal, the run now names the exact case that was in flight and retries the whole shard up to `SWIFT_RUNTIME_TEST_SHARD_ATTEMPTS` (default 2); genuine assertion failures still fail immediately and are never retried. Root-cause guard on the Swift side: every spawned child (`process.exec`, terminals, the Harn VM bridge) is now placed in its own process group via `ProcessSignalSupport.isolateInOwnProcessGroup`, so the existing `kill(-pid, …)` teardown paths are always scoped to that child's own descendants instead of relying on the child happening to be a process-group leader.
- Wire /debug and /verbose to real Rust TUI state instead of the generic delegated fallback.
- Headless agent dry-runs no longer block on first-run workspace discovery before emitting the preview.
Preserve line-edit anchors when the Rust TUI edit dispatcher re-normalizes typed batch operations.
- Surface verification escalation receipts in the TUI.
Bound eval repair-loop context growth by passing auto-compaction guardrails through the Rust headless host.
Support `--dry-run` in the Rust headless agent surface used by eval runners.
- Eval readiness diagnostics now use the same effective task, project, and pipeline input as agent runs, meter denominator math is shared across operator reports and sweep-health, and concurrent worker re-entry preserves behavior-affecting eval options.
- Keep the Rust TUI engine pinned to the bundled Harn runtime and give the
  in-process ACP engine thread enough stack for live eval runs.
- Run eval host-tool preflight outside the Harn filesystem sandbox so pipx and
  Homebrew language servers are detected correctly.
- Harden local-agent web console auth handling, proxy headers, and request limits.
- Interactive `/context`, `/env`, `/scan`, `/eval`, `/monitor-pr`, `/learn`,
  and `/library` now invoke the shared Harn pipeline driver instead of the
  generic Rust TUI fallback (#1560).
- Rust TUI: re-pinned the bundled harn runtime to **v0.8.53** and wired
  harn's new `AcpServerConfig::with_read_only_roots` (harn#2726) so the
  in-process ACP engine registers the bundled pipelines root as a read-only
  sandbox root. The standalone `burin-headless`/`burin-tui` binary can now
  read its own `@partials/...` assets when run in ANY user repo (the
  pipeline tree lives outside the user's workspace), closing the sandbox
  read-root gap tracked from the #1364 standalone-pipeline work. v0.8.53 also
  ships harn#2707 (text-mode `<tool_call>`-wrapper stripping + fail-loud on a
  model-less agent turn).
- Pin the Rust TUI to Harn v0.8.57 for the sandbox standard-device fixes.
- Keep mutating tools available through discovery-heavy Rust TUI eval turns so
  write attempts do not fail with a tool-ceiling denial.
- Bump the bundled Harn runtime to v0.8.69: fixes an agent_progress-spam stall (#3004), an adaptive-budget boundary-extension bug (#2999), and remaps the reserved `<tool_call>` token delimiter (#2978).
- Bumped the bundled Harn runtime to v0.8.76, picking up the Windows process sandbox/release-binary fixes and refreshed provider catalog support.
Update bundled release metadata to report the Harn v0.8.55 runtime.
- Bundled Harn runtime updates to v0.8.58 so the Rust TUI eval surface uses the official sandbox and provider-catalog fixes.
- preserve raw headless tool-call payloads for eval harness diagnostics
Avoid dropping the headless in-process ACP transport from inside the driver Tokio runtime.
- Headless agent runs now route `ask_user` host-bridge calls through the real
  process boundary and return the best-effort no-human sentinel instead of an
  unimplemented host-method error.
Headless `ask_user` calls now return a no-human-present best-effort sentinel instead of falling through to a null host response.
Switch Rust headless auto-approve sessions into ACP code mode before prompting.
- Headless help and status messages now use the current `burin-headless` command instead of the retired `burin --headless` spelling.
- `burin-headless agent` saved conversation artifacts now retain incomplete
  reasons, terminal errors, and outcome kinds when a run stops before a normal
  completion.
- `burin-headless agent` now writes project-local conversation snapshots and
  NDJSON logs so `sessions list` and the portal can discover headless dogfood
  runs.
- `burin-headless env profile --write` now writes
  `.burin/environment-profile.json` and honors `--root` for subproject profiles
  (#2924).
- Headless eval preflight launches the current TUI bundle entrypoint and resolves QC defaults through the TUI host.
Keep Rust headless eval tool subprocess caches inside the project sandbox,
recognize canonical tool-result headers in the completion gate, and use the
fixture-local Python environment for the py-smoke verifier.
Preserve structured headless agent traces on incomplete turns and no-response failures.
- Rust headless (`burin-headless`) hardening for running against a user's own foreign repo across languages and providers: (1) **pre-flight API-key check** — after resolving `--model` to a provider, headless now reads the bundled provider catalog's `auth` (`required` + `env[]`) and fails fast with an actionable error naming the provider and the required env var(s) (e.g. `OPENROUTER_API_KEY`) BEFORE spawning the engine, instead of producing a confusing empty turn; (2) **unknown-alias no longer silently falls back to Ollama** — a `--model` that isn't in the catalog now errors with guidance unless it looks like a deliberate local tag (`model:tag`) or provider-qualified id (`vendor/model`), in which case it passes through with a stderr warning; (3) **multi-language test/build command detection** — `project.scan`/`test_commands` now also detect Java/Kotlin (Gradle `./gradlew`), Java (Maven `mvn`), Ruby (`rake`/`rspec`), and C#/.NET (`dotnet`) alongside the existing Rust/Go/Python/npm/Swift; (4) **exec timeout floor raised** from 30s to 120s so cold `npm test`/`go test ./...`/heavy pytest suites finish (still overridable per-call and still kills genuine hangs); (5) **`workspace.search` implemented** — previously returned null, now a ripgrep-style grep over the gitignore-aware walk using `regex` (pattern) + `globset` (`file_glob`), returning `relpath:line:text` matches / `No matches found.` / `Error: ...` with no `rg` binary dependency.
- `burin-headless agent` now supports `--llm-mock` and
  `--llm-mock-record`, matching the eval runner's replay and recording
  contract.
Let Rust headless edit and scaffold tools fall back to native Harn filesystem writes when no workspace write host capability is present.
`burin-headless agent --no-web` now disables web tools instead of failing as unsupported.
- Headless preflight passes structured task input into the Harn pipeline.
- `burin-headless preflight` now includes the resolved provider in its pipeline input when available, so runtime health output no longer reports `<none>` for catalog-resolved model routes.
- `burin-headless preflight` now exits non-zero and reports `ok: false` when
  the preflight pipeline returns a semantic failure instead of wrapping it as a
  successful command.
- Headless/in-process `agent` (and the interactive engine path) now wire the real `BurinHostResponder` and the selected provider/model into `runtime.pipeline_input` (`selected_model`/`selected_provider`), so an agent turn actually calls the LLM and executes tools instead of silently short-circuiting to an empty result.
Capture terminal headless agent outcomes that arrive at the inactivity-timeout boundary so evals distinguish real timeouts from late terminal or budget-exhausted statuses.
Persist headless conversation artifact tool inputs and outputs with secret redaction.
Preserve tool inputs when headless conversation artifact events report inputs and outputs separately.
- Accept `-V` and `--version` in `burin-headless`.
- `workspace.patch_text` host primitive now rejects ambiguous `old_string` matches with the same wording as Harn's `edit_patch_workflow` instead of silently replacing only the first occurrence; approval preview surfaces the ambiguity rather than showing a "+" diff that would be rejected at execution time.
- Importing a remote .harnpack now refuses cross-host redirects and bounds redirect depth, so a download stays on the URL you approved.
- Wire interactive /keys list/status/delete and secure set-from-env through the shared Harn credential pipeline.
- Load exact conversation sessions directly and keep replay tests deterministic.
- Default the local backend's database host to `127.0.0.1` instead of `localhost`, so the `/server` local profile doesn't accidentally connect to a host Postgres on IPv6 (`::1`) instead of the Docker container on IPv4.
Local model preflight now verifies the served `/v1/models` identity, catching stale or mismatched local runtimes before the agent loop starts.
- Headless preflight now fails early when a catalog-local OpenAI-compatible
  provider endpoint is unreachable, instead of delegating into Harn and
  surfacing a late provider error.
- Long autonomous turns (20+ min) no longer die on a fixed `session/prompt` timer. The prompt now uses a heartbeat-driven liveness window: every incoming message from harn slides the window, so an actively-progressing turn runs unbounded and only true silence (no activity for the liveness window, default 600s) trips it. Strictly more permissive than the old total-duration cap.
- Make headless and --print runs fail loudly when a model produces no assistant response, while preserving LLM JSONL diagnostics and structured task/model input for headless agent runs.
Fixed stale `/merge-captain status` and `/merge-captain plan` forwarding in the TUI/headless command bridge.
- Switching the model with `/model` now re-publishes the new model's context window so auto-compaction is budgeted against it (a 256K→128K downshift no longer leaves a stale window that risks transcript overflow), and the model is seeded from the first turn instead of running with an unset window. `/model` is now rejected mid-turn with a clear message, matching `/stop` and `/approve`.
- `burin-headless pr-monitor` now normalizes PR arguments such as bare numbers,
  `owner/repo` pairs, and GitHub PR URLs before invoking the monitor pipeline.
- pr-monitor ignores superseded failed check reruns and unknown mergeability while polling
- `burin-headless pr-monitor` now runs through the Rust host bridge so live
  `prmonitor.*` capabilities can fetch PR snapshots instead of returning
  `gh_unavailable`.
- `burin-headless preflight --model <local-alias>` now reports a successful
  model-only local-runtime preflight when the selected endpoint is reachable,
  instead of falling through to Harn and failing with "missing task input".
- `/worktree-prune` now honors environment-profile disposable artifact policies
  and clears those caches before removing a reclaimable worktree (#2923).
- Refresh OpenRouter Mistral model IDs so model catalog consumers no longer surface retired `*-latest` routes.
- Reject workspace-host file operations that resolve outside the project root.
- Require the API token on exposed local agent web-console workspace routes and preserve path-prefixed API proxy URLs.
- Require the local agent web console token before proxying API requests or reverting workspace files.
- /restore: both-mode partial failures now surface a recoverable summary instead of a bare error, and conversation rewind no longer miscounts mid-turn steers
- Fix `scan_workspace` and rules-based codemods/lint failing with a `builtin_call` / `-32601` host error: the in-process engine now installs the `rules`/`lint` host capability (`harn_rules_hostlib::install`) alongside the defaults, so `hostlib_rules_search`/`hostlib_rules_report` are registered for both the interactive TUI and the headless eval host (broken since #1381).
Make Rust TUI CI bootstrap rustup on self-hosted runners before installing toolchain components.
- Scope remembered `process.exec` approvals by `env_mode` so secret-inheriting runs need explicit matches.
Filename-like search queries now surface matching project file paths before text hits,
preventing corpus fixtures from poisoning grounding.
Fixed saved-session lists so they show the persisted conversation status instead of null.
- Signed .harnpack bundles no longer auto-run on an unverified signing key id; Burin now always prompts before running an imported pack.
- Stop exposing generated context digests as TUI skills; context digests now flow through typed system reminders instead of skill-body prompt injection.
- Missing-path structural edits in the TUI agent now recover from a uniquely
  edited file whose outline contains the requested `symbol_name` or
  `function_name`, while ambiguous targets still fail validation.
- Wire Rust TUI `/copy`, `/expand`, and `/peek` to real tool-call timeline output instead of the delegated fallback.
- Ctrl+F transcript search now captures its own query input, keeps the prompt draft unchanged, and jumps the transcript window to the selected match on Enter.
- The TUI `!` shell passthrough now blocks obvious project-wiping `rm -rf`
  commands before running them from the project root.
- Ship the Rust `burin-headless` binary through `@burin/cli`, update local
  headless/server docs, and remove stale Node/Ink TUI install paths from CI
  prewarm and developer scripts. `burin-headless version` now reports the
  embedded Rust TUI version outside a source checkout.
Fixed headless provider diagnostics so `check` and `diagnose` see catalog-declared API keys from the process environment and project `.env` files.
- TUI turn failures now show actionable messages, keep detailed diagnostics in the transcript, and hide embedded Harn INFO logs unless debug tracing is enabled.
- TUI feedback annotations now redact likely provider credential values before writing portal JSONL.
Fixed `burin --help` and `burin --version` so they print before terminal startup instead of panicking outside a TTY.
- Two documented global keybindings that previously silently no-opped now work: `Ctrl+D` toggles the runtime debug flag and opens the diagnostics overlay (mirroring `/debug`), and `Ctrl+O` copies the latest assistant message to the clipboard (mirroring `/copy assistant`). Both were bound in the default keymap but had no handler in the interactive event loop (#1560).
- `/mcp auth <server>` now forwards configured MCP OAuth client IDs, secret
  references, and scopes to Harn instead of only sending the server URL.
Redact secret-shaped values in ACP trace frames and equals-form agent-server API keys in dry-run output.
- Tool-result previews, spooled outputs, and headless bare-error JSON now redact
  common secret values before persisting or displaying local text (#2757).
- Conversation artifacts now redact URL userinfo and sensitive query parameters
  before writing TUI/headless JSON and NDJSON files.
- TUI workspace edits now include JSONL appends in undo history, invalidate both paths on moves, and summarize move arguments consistently.
`/worktree prune` no longer risks reclaiming an actively-used worktree when its path is a symlink: the in-use guard now compares canonicalized paths, matching the symlink-resolved cwds that `lsof` reports.

## 0.2.0 — 2026-05-16

### Added

- /changelog full-screen viewer (↑/↓ versions, PgUp/PgDn scroll, Esc closes)
- startup changelog flash with 5 s countdown auto-dismiss (one-shot per release)
- pretty progress bar during LLM-enriched repo scan; only shown when enrichment actually runs

### Changed

- /model now warns above the input that the new model takes effect after /clear
- TUI version is now read from crates/burin-tui/VERSION; bumped via pnpm run tui:bump

## 0.1.0 — 2026-05-16

- Initial tracked release. Earlier development was undocumented.
