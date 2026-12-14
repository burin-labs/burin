# Context assembly

How Burin decides what bytes reach the model on a turn, which invariants that
decision must satisfy, and who owns each fragment.

This page is reference and explanation. For the measurement procedure, run
`scripts/context-hygiene-census.harn`; for the economic cache signal on one run,
run `scripts/eval-cache-stats.harn`.

## The turn layout

Every provider call is assembled from four regions, in this order.

| Region | Contents | Stability requirement |
| --- | --- | --- |
| Tool schemas | The served tool list | Byte-stable for the life of a session and call role |
| System slot | Persona, mode overlay, loop contract, tool-call discipline, capability profile rows | Byte-stable for the life of a session and call role |
| Carried history | Prior user messages, assistant turns, tool results, and durable context directives | Append-only |
| Turn tail | Reminders whose content changed this turn | Free to change every turn |

The order is not a house style. Anthropic's prompt cache builds prefixes in the
order `tools`, then `system`, then `messages`, and a change at one level
invalidates that level and every level after it, so a tool list that changes
shape costs the entire cached prompt.

A fragment belongs as early as it can while still being honest. Content that is
the same on turn 40 as on turn 1 belongs in the system slot. Content that
changes belongs in the tail, never spliced into the middle of history.

## Invariants

Each invariant names the shape it forbids, because the failure is usually
invisible: a duplicated fragment reads as thoroughness and a rewritten history
reads as an update.

**I1. The static head is byte-stable within a session and call role.** The tool
schemas and the composed system slot must hash identically on every call of one
lane. Anything that varies per turn goes in the turn tail instead. This includes
the tool *list*: dropping tools for a final wrap-up call rebuilds the cached head
at the moment history is longest and costs the most.

**I2. The task statement, the verifier command, and the frozen acceptance
checklist each appear at most once per turn.** The `## Session goal` pin owns the
full frozen checklist. Every other emitter that needs to refer to it cites it or
carries a bounded delta; none reprints it.

**I3. Every reminder is a delta against what the model already saw, and carries
a typed provenance record.** The record names the emitting module, the reason it
fired, its time to live, its dedupe key, and its byte count, and the body is
bounded. An emitter that cannot say why it fired cannot be audited or retired.

**I4. Evidence frames cite receipts by id rather than re-pasting output the
model already has.** A verification failure or judge rejection may quote a
bounded excerpt; the full output is already in the tool result the model read.

**I5. The cacheable prefix is monotone within a conversation.** After the first
call of a lane, no fragment is inserted, rewritten, or removed before the first
byte that already differed. Growth at the tail is the healthy shape.

**I6. Compaction preserves I2 and records what it dropped.** A compaction that
silently discards fragments turns a later census into fiction.

Single-shot calls are exempt from I5 by construction: a judge scoring a new
candidate shares no message with the previous judge call. Its cache lever is the
shared static head, not message stability. Conflating the two is why the census
classifies `fresh_conversation` separately from `prefix_break`.

## What the census measured

Over twelve preserved runs (eleven `go-feat`, one `js-test` with no transcript),
14.24 M actor input tokens against 134 K output, 91% of prompt tokens served
from cache, 1.245 M cache-write tokens.

### Prefix shape, by call role

| Call role | Lanes | Calls | Comparable pairs | Monotone | Prefix breaks | Fresh conversations |
| --- | --- | --- | --- | --- | --- | --- |
| `agent.main` | 20 | 374 | 273 | 273 | 0 | 0 |
| `completion.judge` | 17 | 56 | 28 | 8 | 0 | 20 |
| `burin.classify.task_intent` | 9 | 12 | 3 | 0 | 0 | 3 |

**I5 holds today.** Zero interior rewrites in 304 comparable pairs. The same
code path reports a break when given one: `classify_prefix_pair` is asserted
against an interior rewrite, a dropped interior message, and a truncated
history, so this zero is a measured zero rather than an unmeasured one.

I1 holds in 45 of 46 lanes. The exception is one actor lane whose final call
drops from twelve tool schemas to zero and swaps the system prompt, at a point
where seventy messages of history were already warm.

### Fragment bytes, by emitter

Reminder fires and body bytes, summed across the twelve runs. `Repeat` is the
share of fires whose body digest the model had already been served.

| Emitter | Owner | Fires | Distinct bodies | Repeat | Bytes |
| --- | --- | --- | --- | --- | --- |
| `burin_structural_working_set+file_view` | `lib/runtime/structural-compaction.harn` | 1174 | 126 | 89.3% | 2158368 |
| `burin_structural_working_set+goal` | `lib/runtime/structural-compaction.harn` | 430 | 24 | 94.4% | 1433411 |
| `burin_structural_working_set+verification_state+outstanding` | `lib/runtime/structural-compaction.harn` | 137 | 29 | 78.8% | 168945 |
| `runtime_feedback+verify_completion` | `lib/runtime/ephemeral-feedback.harn` | 159 | 27 | 83.0% | 116236 |
| `goal_recitation+acceptance_checklist` | `lib/runtime/goal-refinement.harn` | 23 | 11 | 52.2% | 74135 |
| `runtime_feedback+post_turn` | `lib/runtime/ephemeral-feedback.harn` | 48 | 36 | 25.0% | 72171 |
| `runtime_feedback+error_retrieval_grounding` | `lib/runtime/ephemeral-feedback.harn` | 189 | 8 | 95.8% | 43848 |
| `verification_state+verify_next` | `lib/runtime/verification-prompt.harn` | 59 | 10 | 83.1% | 16874 |
| `verification_state+passed` | `lib/runtime/verification-prompt.harn` | 46 | 8 | 82.6% | 8832 |
| `grounded_review+code_review` | unmapped | 8 | 4 | 50.0% | 7504 |
| `runtime_feedback+no_progress_streak` | `lib/runtime/ephemeral-feedback.harn` | 28 | 8 | 71.4% | 4411 |
| `burin_corrective+advisory_write_pressure` | `lib/runtime/workflow/corrective-lifecycle.harn` | 20 | 11 | 45.0% | 2360 |
| `runtime_feedback+stall_diagnostics` | `lib/runtime/ephemeral-feedback.harn` | 5 | 1 | 80.0% | 880 |

Two emitters carry 87% of all reminder bytes, and both repeat around nine in ten
fires. `grounded_review+code_review` fires in preserved runs but has no owner in
the tree or in pinned Harn; it is an emitter that was removed without its
receipts being retired.

### Where the actor's context actually goes

Composition of the final served context, summed over every actor session with
message lineage:

| Semantic kind | Messages | Bytes | Repeat bytes |
| --- | --- | --- | --- |
| `tool_result` | 452 | 995865 | 0 |
| `context_directive` | 235 | 613221 | 30329 |
| `user` | 14 | 42012 | 0 |
| `assistant` | 26 | 11454 | 0 |

Context directives are a third of the actor's context overall, and on the
flagship run (`20260829-123950`) they are the *largest* region in three of four
sessions, between 52% and 62%, ahead of tool results.

The gap between a 90% emission-repeat rate and a 5% served-repeat rate is the
dedupe key doing its job: a reminder that fires every turn with a stable key
replaces its slot rather than appending. High emission repeat is therefore
wasted emitter work and churn risk, not directly wasted tokens. Do not quote one
figure as the other.

## How peers solve this

Read from source at the commits named, not from documentation.

**OpenAI Codex** (`6478a751`) is the only one of the six that de-duplicates by
typed state diff rather than string matching. Every injectable fragment
implements `ContextualUserFragment` with a stable `content_kind` and its own
recognition markers (`codex-rs/core/src/context/mod.rs`); above them, seventeen
`WorldStateSection`s each hold a serializable snapshot and emit a fragment only
when an RFC 7386 merge-patch shows the section changed
(`core/src/context/world_state/mod.rs`). Injected content lands at the tail
immediately before the new user message (`core/src/session/turn.rs:226-250`).
Provenance is two-sided: each content block carries its `ContentItemKind` to the
model, and a `RolloutItem::WorldState` full-or-patch record is persisted per turn
and replayed on resume. Tool schemas get content-derived identity in one mode,
a UUIDv5 of the serialized schemas (`core/src/client.rs:938-970`). Codex asserts
placement by test name: `prefixes_context_and_instructions_once_and_consistently_across_requests`
and `send_user_turn_with_no_changes_does_not_send_environment_context`.

**Goose** (`8ae4e4ba`) never deletes a message; it flips a persisted
`agent_visible` bit and projects before each call. `MessageMetadata.operations`
records what each operation did to each message, explicitly so a rebuilt
pipeline can read back what already happened. Its per-turn block is composed
once and appended last, with the source comment "composed once per turn,
persisted as an agent-only user message, never moved or edited afterwards"
(`moim.rs:71-73`). Cache behaviour is a typed registry (`CacheSemantics`) rather
than an inference, guarded by `tests/prefix_invariance.rs`, which asserts that
cache-relevant bytes a provider has already seen never change.

**Cline** (`48d63852`) keys file-read de-duplication on a read *locator*
(`path`, or `path:start-end`) rather than a path, and replaces superseded reads
with `[outdated - see the latest file content]`. Its most transferable decision
is that the rewrite is **batched**: it commits only once reclaimable bytes reach
64 KB, with the comment "to avoid breaking provider prefix caches on every
re-read".

**Aider** (`5dc9490b`) is the counterexample. `ChatChunks.all_messages()` orders
`system + examples + readonly_files + repo + done + chat_files + cur + reminder`,
placing the repo map *before* chat history and inside the cached prefix, so a
history summarization invalidates it.

**SWE-agent** (`3ea751c0`) re-derives wire messages every step through pure
history processors and never mutates history. Its `LastNObservations` docstring
concedes that eliding recent observations "will break prompt caching", and its
`polling` parameter exists only to quantize the elision boundary so the prefix
stays stable for several turns.

**OpenHands** (agent-sdk `9d143aac`) injects skill and rule knowledge into the
owning event's own message via `extended_content`, deduped once per conversation
by skill name in `ConversationState.activated_knowledge_skills`. Condensation is
an event carrying `forgotten_event_ids` and a summary offset, so the projection
stays replayable rather than destructive.

**Anthropic** publishes the caching contract Burin is billed under: prefixes
build `tools`, then `system`, then `messages`; changes at one level invalidate
that level and all later ones; tool definitions invalidate everything; the
lookback window is twenty blocks per breakpoint, so a growing conversation can
push a breakpoint out of range. Context editing
(`clear_tool_uses_20250919`) exists as a first-party way to drop old tool
results, and its own documentation warns that clearing invalidates the cached
prefix, which is why it offers `clear_at_least` to make each invalidation buy
enough.

The recurring lesson across three of the six, stated in their own comments, is
that **a correct de-duplication rewrite is a cache-invalidating rewrite**.
Cline batches to 64 KB, SWE-agent quantizes the boundary, Goose filters on exact
text equality. Any Burin change that rewrites carried history must pay the same
tax deliberately rather than discover it.

## Dispositions

One row per emitter the census observed, plus the structural regions.

| Fragment | Disposition | Invariant it must satisfy |
| --- | --- | --- |
| Tool schemas | Keep as is; add an executable stability check | I1 |
| System slot segments (`system[0]`, `primary:system`, `primary:loop_contract`, `primary:native_tool_contract`, `primary:progress_nudge`, `profile:git`, `system[1]`) | Keep as is | I1 |
| `agent.prefix_stabilization` flag | DONE: flag and `deferred_tail` arm deleted | I1 |
| `burin_structural_working_set+goal` (the `## Session goal` pin) | Keep as is; it is the designated single owner of the frozen checklist | I2 |
| `burin_structural_working_set+file_view` | DONE: unchanged durable reminders retained by Harn's provider lifecycle | I3 |
| `burin_structural_working_set+verification_state+outstanding` | DONE: unchanged durable reminders retained by Harn's provider lifecycle | I2, I3 |
| `verification_state+verify_next`, `verification_state+passed` | Keep as is; bounded, single-slot, ttl 1 | I3 |
| `runtime_feedback+verify_completion` | NOT DONE, premise falsified on re-measure; see below | I2, I4 |
| `runtime_feedback+error_retrieval_grounding` | DONE: delta-only on the durable injection path | I3 |
| `runtime_feedback+no_progress_streak`, `+stall_diagnostics`, `+post_turn` | Keep as is | I3 |
| `burin_corrective+advisory_write_pressure` | Keep as is | I3 |
| `grounded_review+code_review` | Delete: no owner in the tree or pinned Harn | I3 |
| Every reminder emitter | Route through one typed `ContextFragment` chokepoint | I3 |

Three of these deserve their reasoning stated.

**`agent.prefix_stabilization` was deleted, not flipped.** The flag existed
to lift a churning per-turn body out of the system slot so the composed prefix
would become byte-stable. The census says the body does not churn: 45 of 46
lanes serve exactly one distinct system-prompt hash with the flag OFF. Turning
it ON would have moved stable bytes out of the cheap cached region into a
per-turn tail and made the prompt slightly worse. The problem it solved was not
a problem that exists, and a default-OFF arm nobody can justify turning on is a
second code path with no owner.

**`runtime_feedback+verify_completion` does not restate the goal pin.** The
disposition above was written from a run that predates the goal-pin and
grading work in #7370, #7371, #7376, #7378, #7435 and #7439, where the frame
re-pasted the objective, the acceptance checklist and the runtime contract that
the goal pin already carried the same turn. Re-measured on `eval-go-feat-20260829-175658` (gpt-5.6-luna, post-#7435):
22 fires, 30,874 bytes, 6 distinct bodies, 72.7% repeat. The body is a per-turn
diagnostic frame — the first failing diagnostic and its source line, the
consecutive-failure count, a same-file edit-batching hint, and the clean-checkout
contract. It names no objective and no checklist item, so there is nothing to
replace with a citation. It remains a durable slot with a high repeat rate and is
a candidate for the delta-only registry in
`lib/runtime/ephemeral-feedback.harn`; that is a separate decision about whether
a failure nudge should re-assert itself, not a de-duplication of the pin.

**The one real I1 violation is the tool list, not the system prompt.** One lane
dropped twelve tool schemas to zero on its last call. That is five percent of
lanes, but it invalidates `tools`, `system`, and every message at the turn where
history is longest. The fix is that a wrap-up call is a different call role with
its own lane, or it keeps the tool list and simply is not permitted to use it.

**The judge should keep its own prefix.** Sharing the actor's prefix is
attractive because the actor's static head is large, but the arithmetic does not
support it. Every judge call is a fresh two-message conversation: 20 of 28
consecutive pairs share nothing at position zero. The judge's own system prompt
runs 10.0 to 19.5 KB depending on the session, is byte-stable within its lane,
and it serves zero tool schemas. The actor's head is 26.2 to 30.4 KB of system
prompt plus 27.1 to 32.7 KB of serialized tool schemas. Sharing the head would
therefore prepend roughly 55 to 63 KB of instructions the judge must not follow,
on every judge call, to avoid re-writing a prefix of at most 19.5 KB that is
already being read warm within its lane. Keep the roles separate; the judge's
cache lever is its own stable system prompt, which it already has.

## Blind spots

- The census aggregates system-slot segments by `(call role, segment id)` and
  pools across sessions within a run, so a run with several actor sessions shows
  more than one digest per segment for benign reasons. The per-lane
  `distinct_system_prompt_hashes` column is the trustworthy I1 signal.
- Four preserved runs predate message lineage. Their lanes are reported as
  unmeasurable rather than counted as clean; 273 of 374 actor calls carry
  lineage.
- Repeat is measured at emission. The billed cost of a repeat depends on the
  dedupe key collapsing it, which the census reads separately in the
  final-context table.
- No run in the corpus exercised compaction to completion, so I6 is stated but
  unmeasured.
