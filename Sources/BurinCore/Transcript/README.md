# BurinCore.Transcript

Canonical, in-memory transcript model shared by every Burin surface that
renders an agent conversation — CLI, TUI bridge, and IDE (Agent sidebar /
Agent mode / Pair-programming mode). It collapses three independent shapes
for the same data onto one observable source of truth in `BurinCore`.

This README defines the cross-surface contract. The model was adopted in
phases:

| Phase | What it does                                                                |
|-------|-----------------------------------------------------------------------------|
| B1    | defines the model + store                                                   |
| B2    | maps ACP `tool_call` / `tool_call_update` envelopes → `TranscriptMutation`s |
| B3    | shared `ToolPresentation` (icons / colors / labels)                         |
| B4    | shared input/output summarizer                                              |
| B5    | CLI lifecycle phases + `--verbose-tools` + per-turn rollup                  |
| B6    | TUI canonical-event wiring + `v` verbose toggle                             |
| B7    | IDE Agent sidebar progressive expand                                        |
| B8    | IDE Agent + Pair-programming on shared `TranscriptView`                     |
| B9    | IDE pipeline-trace adoption; legacy paths deleted                           |

## What lives here

- [`TranscriptEntry.swift`](TranscriptEntry.swift) — the value types:
  - `TranscriptEntry` (enum: `.userMessage`, `.assistantText`,
    `.thinking`, `.toolCall`)
  - `UserMessageEntry`, `AssistantTextEntry`, `ThinkingEntry`,
    `ToolCallEntry` (the four shapes)
  - `ToolCallLifecycle` (parsing / pendingExecution / executing /
    completed / failed / parseAborted)
  - `ToolCallError` (`Category` + `message`)
  - `ToolCallPatch` (partial update for `updateToolCall`)
  - `TranscriptMutation` (the apply API)
  - `TranscriptStoreEvent` (the delta stream)
- [`TranscriptStore.swift`](TranscriptStore.swift) — the observable store:
  - `apply(_:)` single mutation entry point
  - `entries` snapshot read
  - `subscribe()` `AsyncStream<TranscriptStoreEvent>` of deltas
  - `ObservableObject` conformance on Apple platforms (Combine)

## What does not live here

- **Wire decoding**: ACP `session/update` envelopes → `TranscriptMutation`
  is owned by Phase B2 (`TranscriptACPRouter`). B1 stays free of any
  knowledge of the harn wire format so the model is reusable in unit
  tests, replayable from disk, and assemblable from synthetic inputs.
- **Renderers**: CLI / TUI / SwiftUI surfaces are owned by B5–B9.
- **Persistence**: durable storage of past sessions is out of scope for
  the entire epic. The store is purely in-memory.
- **`ToolPresentation` / `ToolSummary`**: icons, colors, labels, and
  input-summary heuristics live in B3 / B4 and run on top of the model
  here.

## Lifecycle state machine

```text
                           ┌──────────────┐
                           │   parsing    │   ← H3/H4 candidate started
                           └──────┬───────┘
                                  │ args complete
                                  ▼
                       ┌────────────────────┐
                       │  pendingExecution  │   ← awaiting dispatch
                       └─────────┬──────────┘
                                 │ dispatched
                                 ▼
                          ┌────────────┐
                          │ executing  │   ← ACP `in_progress`
                          └──────┬─────┘
                                 │
                ┌────────────────┴────────────────┐
                ▼                                 ▼
           ┌──────────┐                     ┌─────────┐
           │ completed │                     │ failed  │
           └──────────┘                     └─────────┘
                                       (carries ToolCallError)

           ┌──────────────┐
           │ parseAborted │   ← terminal, only reachable from `parsing`
           └──────────────┘
```

Older harn binaries that only emit a single completed `tool_call`
envelope skip directly from creation to `.completed` / `.failed` — the
store accepts arbitrary lifecycle transitions, so legacy paths never
regress.

`.parseAborted` is a separate terminal state from `.failed` so the
rolled-up CLI/TUI/IDE summary can distinguish "the model abandoned a
candidate text-mode call" from "the call ran and failed". Renderers fold
parse-aborted entries into the per-turn rollup count rather than
displaying half-written args.

## Mutation contract

`TranscriptStore.apply(_:)` is the only mutation entry point. Mutation
semantics:

| Mutation                  | Behavior                                                                                              |
|---------------------------|-------------------------------------------------------------------------------------------------------|
| `appendUserMessage`       | Always appends a fresh row.                                                                           |
| `beginAssistantText`      | Appends a streaming text row with `isStreaming = true`.                                               |
| `appendAssistantText`     | No-op if the id is unknown. Else appends to `text`.                                                   |
| `finishAssistantText`     | Sets `isStreaming = false`.                                                                           |
| `beginThinking`           | Same as begin-assistant, for thinking deltas.                                                         |
| `appendThinking` / finish | Same.                                                                                                 |
| `beginToolCall`           | Upserts. If a placeholder pre-exists (out-of-order), it is promoted in place.                         |
| `updateToolCall`          | Upserts. If the entry doesn't exist yet, a placeholder is created so the patch has somewhere to land. |
| `finishToolCall`          | Convenience: equivalent to `updateToolCall` with lifecycle + endedAt + clearRawInputPartial.          |
| `clear`                   | Empties the store.                                                                                    |

**Out-of-order updates**: harn's emission contract permits a
`tool_call_update` to arrive before its initial `tool_call` envelope on
flaky transports. The store handles this by upserting on every update —
a placeholder `ToolCallEntry` is auto-created with whatever fields the
patch supplies, and the eventual `beginToolCall` (if it arrives) fills
in the missing pieces without regressing further-along lifecycle state.

## Observation surfaces

Pick the one that fits the consumer:

### `ObservableObject` (Apple / SwiftUI)

```swift
struct TranscriptView: View {
    @ObservedObject var store: TranscriptStore

    var body: some View {
        ForEach(store.entries) { entry in
            TranscriptRow(entry: entry)
        }
    }
}
```

Internally the store calls `objectWillChange.send()` once per applied
mutation. Multiple mutations issued in tight succession from a
background queue are coalesced by SwiftUI's runloop bridge — the view
re-reads `entries` once per tick.

### `AsyncStream<TranscriptStoreEvent>` (cross-platform)

```swift
let store = TranscriptStore()
Task {
    for await event in store.subscribe() {
        switch event {
        case .appended(let entry):  render(append: entry)
        case .updated(_, let entry): render(replace: entry)
        case .cleared:              clearScreen()
        }
    }
}
```

Used by the TUI bridge (consumed across the JSON-RPC boundary into
`crates/burin-tui/`).
The stream emits *deltas only* — it does
not back-fill the existing `entries` at subscribe time. Subscribers that
need the current state should call `entries` once after subscribing.

Multiple subscribers are supported; each receives every event. Cancelling
the stream (or letting it deinit) automatically removes the continuation
from the store.

## Cross-platform constraints

The model and store compile and run identically on macOS, Linux, and
Windows. Concretely:

- Foundation only on Linux. No `import os`, no `import AppKit`, no
  `import SwiftUI`. Combine is opt-in behind `#if canImport(Combine)` and
  is only used to gate the `ObservableObject` extension and the manual
  `objectWillChange` publisher.
- Thread-safe internally via `MutexBox<State>` (the same `NSLock`-backed
  primitive used by `HarnSessionRegistry`). Reads and writes can come from
  any thread / actor without external synchronization.
- No actor isolation (`@MainActor`, `actor`). CLI consumers that have no
  main actor available can call `apply(_:)` directly from any queue.

## Forward-compatibility

`ToolCallEntry` is wide on purpose. Most fields are optional and start
nil; they fill in as Phase A enrichments land:

- `kind` — populated by harn pipelines that ship `ToolAnnotations`.
- `executor` — H5: `harn_builtin` / `host_bridge` / `mcp_server` / etc.
- `totalDurationMs` / `executionDurationMs` — H1.
- `error.category` — H2.
- `rawInputPartial` — H3 (text mode) / H4 (native streaming).

Renderers must tolerate any subset being absent. This keeps the model
forward-compatible with future harn versions that add fields without
breaking older Burin builds.
