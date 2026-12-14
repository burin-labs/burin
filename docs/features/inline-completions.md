# Inline AI completions

Burin's inline completion subsystem has two surfaces:

- Cursor ghost text: an LLM-predicted continuation at the current cursor.
- Next-edit prediction: a deterministic same-buffer edit chain after a
  whole-token rename, previewed as a small ghost diff and accepted with Tab.

It is *off* by default; the toggle lives in
`Settings → Agent → Enable AI inline suggestions`.

The differentiator over Cursor / Copilot / Cline is that **every shown
suggestion is auditable**: each one writes a small JSONL record under
`.burin/inline-completions/<session-id>/<seq>.jsonl`, and accept/reject
decisions are forwarded into Harn's trust graph (`OpenTrustGraph`). You
can replay any suggestion against the same model later via the bundled
`harn` helper script and inspect per-model acceptance rates in the
trust sidebar.

## Wiring

```text
NativeCodeEditorView ──debounce──> GhostTextService
                                       │
                                       ├─ provider selection (CompletionModelSettings)
                                       ├─ language gate     (InlineCompletionPolicy)
                                       ├─ cost-cap gate     (InlineCompletionPolicy)
                                       ├─ latency budget    (InlineCompletionPolicy)
                                       └─ Harn pipeline     (oneshot/ghost-text.harn)
                                                │
                                                ▼
                                        llm_completion() ──> suggestion text
                                       │
GhostTextSuggestion (text + replay handle)
                                       │
                                       ▼
NativeCodeEditorView (renders ghost overlay)
                                       │
                Tab │ Esc │ supersede │ dismiss
                                       │
                                       ▼
                          InlineCompletionReplayRecorder
                          ├─ appends decision line to the tape
                          └─ queues handoff for the trust graph
                                       │
                                       ▼
                       InlineCompletionTrustGraphSyncer
                          (coalesces 750 ms, then runs)
                                       │
                                       ▼
            harn run inline_completion_trust.harn ──> trust_graph_record(...)
```

Next-edit prediction reuses the same policy, telemetry, replay tape, and
trust-graph handoff. The first implementation is deliberately simple:
when the user replaces one whole identifier with another in the current
buffer, `NextEditPredictionService` finds the remaining whole-token
occurrences, orders them from the cursor forward with wraparound, and
caps the chain at 24 candidates. Tab first jumps to the next candidate;
Tab again applies the replacement and advances. Esc dismisses the chain.
Normal ghost text is suppressed while a next-edit chain is active.

## Replay tape format

Schema: `burin.inline_completion.v2`. Each tape file is JSON Lines.

| Line | `event` | Required fields |
| ---- | ------- | --------------- |
| 1 | `shown` | `record_id`, `session_id`, `seq`, `timestamp`, `language`, `file_path`, `cursor_offset`, `provider`, `model_id`, `completion_kind`, `local`, `context_hash`, `cached`, `timed_out`, `latency_ms`, `cost_usd`, `suggestion`, optional `prompt: { prefix, suffix }` (omitted in `metadata_only` replay mode) |
| 2 | `decision` | `record_id`, `decision` ∈ `accepted` \| `rejected` \| `superseded` \| `dismissed` \| `timed_out`, `decision_latency_ms` |
| 3+ | `trust_emitted` | `record_id`, `timestamp` — appended after the trust-graph syncer acknowledges the decision |

`completion_kind` is `ghost_text` for cursor completions and
`next_edit` for next-edit predictions. Next-edit `shown` entries also
record `chain_id`, `candidate_index`, `replacement_range`, and
`original_text`; the `suggestion` field is the replacement text.

The `context_hash` is `sha256(prefix \0 suffix \0 model_id \0 language)`
so two suggestions from the same context dedupe to one tape lookup key
even across sessions and models.

`local: true` means the completion never left the machine — set when
the provider is `ollama`, `llamacpp`, `local`, or `mlx`. The same flag
drives the privacy badge in Settings.

## Replaying a tape

```sh
harn run \
  /Applications/Burin\ Code.app/Contents/Resources/harn-scripts/inline_completion_replay.harn \
  -- /path/to/<project>/.burin/inline-completions/<session>/<seq>.jsonl
```

Output is one JSON object on stdout containing the original suggestion,
the replay suggestion, and a `matches_original` boolean. Next-edit tapes
return a receipt with `skipped_reason: "deterministic_next_edit"` because
there is no model call to replay. Tapes saved with
`Settings → Agent → Replay tape` set to `metadata` skip the re-run
because the prompt slice was deliberately not persisted.

## Trust-graph emission

Each accepted/rejected suggestion is appended to the trust graph as:

```jsonc
{
  "agent": "inline-completion/<provider>/<model_id>",
  "action": "accepted" | "rejected" | "dismissed" | "timed_out",
  "outcome": "success" | "denied" | "timeout",
  "autonomy_tier": "suggest",
  "cost_usd": <number>,
  "metadata": {
    "session_id": "...",
    "record_id": "...",
    "language": "swift",
    "completion_kind": "ghost_text" | "next_edit",
    "chain_id": "...", // next_edit only
    "candidate_index": 0, // next_edit only
    "context_hash": "...",
    "local": true,
    "latency_ms": 87.0,
    "decision_latency_ms": 412.0,
    "tape_path": "/abs/path/to/<seq>.jsonl"
  }
}
```

`harn trust query --agent inline-completion/...` returns the score for
a specific completion model. The Burin trust sidebar groups them
under the same record stream.

`Settings → Agent → Forward decisions to the trust graph` toggles the
emission — the replay tape is always written (cheap local I/O), but
the Harn helper is only invoked when emission is on.

## Settings reference

| Setting | Key | Default | Notes |
| ------- | --- | ------- | ----- |
| Enable | `enableGhostText` | off | Master gate. |
| Provider | `burin_completionProvider` | `Ollama` | Any `LLMProviderType`. |
| Model | `burin_completionModel` | `qwen2.5-coder:1.5b` | FIM-capable model id. |
| Latency budget (ms) | `burin_completionLatencyBudgetMs` | 200 | Slider, 50–500. p99 ceiling. |
| Cost cap (USD per 1k) | `burin_completionCostCapPer1kUSD` | 0 (off) | Pause completions for the session once exceeded. |
| Replay tape mode | `burin_completionReplayMode` | `full` | `full` \| `metadata_only` \| `off`. |
| Forward to trust graph | `burin_completionTrustEmit` | on | When `off`, decisions stay local. |
| Disabled languages | `burin_completionDisabledLanguages` | "" | Legacy CSV; per-language overrides take precedence. |
| Per-language overrides | `burin_completionLanguageOverrides` | `{}` | Dict of `language_id → bool`. Default-on for `rust/swift/typescript/python/tsx/jsx`, default-off for `markdown`. |

## Non-goals

- Multi-line ghost text beyond ~5 lines.
- Cross-file edit prediction.
- Cloud-only completion path until launch readiness (issue #481) is met.
