# Event presentation rules

Single source of truth for how the TUI and IDE turn the raw ACP event
stream into a streamlined chronological transcript. Mirror implementations:

- Rust TUI: `crates/burin-tui/render/` plus the transcript state modules under
  `crates/burin-tui/state/`
- Swift: `Sources/BurinCore/Transcript/EventPresenter.swift`

Both implementations must produce identical outputs for identical
fixtures. The fixture suite is shared in spirit: Rust render/state tests and
`EventPresenterTests.swift` walk the same scenarios.

## Goals

- Balance transparency (the user can see what the agent is doing) with
  streamlined display (no BIOS-style flashing, no inside-baseball jargon).
- Preserve full fidelity in `TranscriptStore` and the debug overlay.
  Presentation is lossy *for display only* — never drop events from the
  underlying store.
- Live coalescing as events stream (no retroactive regrouping).

## Aggregation (live, streak-based)

The presenter walks tool-call events in arrival order and groups
consecutive same-key calls into a single `GroupRow`. As soon as an event
with a different streak key arrives, the previous group is sealed.

**Streak key** = `(family, executor)` where `family` is derived from
the call as follows:

| Family       | Calls that match                                          |
| ------------ | --------------------------------------------------------- |
| `web_search` | `web_search`                                              |
| `web_fetch`  | `web_fetch`, `fetch` (or kind `fetch` with non-search)    |
| `mcp:<srv>`  | any call whose `executor` is `mcp:<srv>`                  |
| `lsp`        | any name starting with `lsp_`                             |
| `search`     | kind `search` not already covered by `web_search`         |
| `lookup`     | `tool_search`, `lookup`, `discover_tools`                 |
| `subagent`   | `subagent` (think kind, but special-cased for promotion)  |
| `default`    | anything else — never aggregated                          |

A group with `count == 1` renders as a normal single row (same shape as
today). A group with `count >= 2` renders as a `GroupRow`:

```text
🌐 Searched the web 3× · 1.8s · "react hooks", "tsconfig paths", "vite plugin api"
🔌 linear · 2 calls · 240ms
🎯 lsp · 4 lookups · 88ms
```

`GroupRow` status = worst-of children: `failed > running > completed`.

## Summary samples (per family)

- `web_search`: collect up to 3 keyword tokens per call. Tokenize on
  whitespace + punctuation, strip a small stopword list
  (`the a an of for to in on with and or`), keep tokens with len >= 3.
  Join with a literal `,` and ellipsize at 3 samples with `…`.
- `web_fetch`: ellipsize URL to `host/…/last-segment`. If host alone is
  < 40 chars and there's no path, just host.
- `mcp:<srv>`: in a group, suffix `<count> calls`. In a single row,
  show `<server> · <tool>`.
- `lsp`: collect `path:line` of up to 3 calls. In a group, suffix with
  `<count> lookups`.
- `lookup`/`tool_search`: collect query strings; show first 2.

## LSP / diagnostic merge

When an `edit`/`write`/`patch`/`replace_symbol` tool call completes,
the presenter watches for diagnostics on the **same path** that arrive
within a short window:

- Window: ≤ 2 seconds wall clock OR ≤ 3 events of any kind, whichever
  is shorter.
- Source: any subsequent tool call with kind `read` (or name
  `lsp_diagnostics` / `inspect_test_results`) whose output exposes a
  `warnings: N` and/or `errors: N` count for that path, OR a `log`
  envelope whose payload mentions diagnostics for that path.

When matched, the edit row gets a trailing fragment:

```text
Edited main.test.tsx (+8|-4) · 3 warnings, 2 errors
```

If a follow-up edit on the *same path* lands within the same turn, the
two rows render as one logical line:

```text
Edited main.test.tsx (+8|-4) · 3 warnings 2 errors → re-edited (+2|-1) · 0 warnings
```

## Failure threading

A failed tool call followed by a recovery on the same logical target
(same path for file ops, same query for web/search) renders as a single
multi-fragment line:

```text
Read main.tsx · Tool error reading main.test.tsx (ENOENT) · Read src/main.test.tsx
```

The recovery match is keyed on canonical (kind, target) within a
3-event lookahead.

## Filters (non-debug only)

In debug mode, nothing is filtered — the presenter is a pass-through
identity except for grouping. In non-debug mode:

- Drop `judge_decision` events whose `verdict == "continue"` (these are
  "done_judge rejections" — the agent will just continue, so they read
  as invisible refinement).
- Drop `log` envelopes whose `category` is `internal` or `phase`.
- Drop `typed_checkpoint`, `tool_call_audit`, `loop_control_decision`.
- Drop `turn_start`/`turn_end` (turn boundaries are implicit in
  message grouping).

## Subagent promotion

`worker_update` events are promoted to a first-class transcript card:

```text
↳ Subagent · "summarize doc tree" · running 12s
```

In-place updates as `status` evolves (`pending → running → completed`).
On `completed`/`failed`, the duration freezes and the card becomes a
historical row.

## Reasoning / thinking (non-debug)

A single pulsing `Thinking…` row carries the most recent ~80 chars of
`agent_thought_chunk` content, replaced on each chunk:

```text
… reasoning… "checking whether the cache key needs to include the model id"
```

The row vanishes the moment the next `agent_message_chunk` or
`tool_call` arrives.

In debug mode the existing full-stream thought view is preserved.

## File edits

Every completed file edit/write/delete/move call is also pushed into
the `ReviewStore`, indexed by the current turn id. The transcript
itself still renders the per-call row; the `<TurnEditSummary>` and
`<ReviewPane>` consume the same `ReviewStore` data.

The presenter does not modify edit rows beyond the LSP-merge step
described above.

## Determinism

Given the same ordered event stream and the same debug-mode flag, the
presenter MUST be deterministic. Tests pin this with fixtures. The TS
and Swift implementations must agree byte-for-byte on the rendered
summary strings.
