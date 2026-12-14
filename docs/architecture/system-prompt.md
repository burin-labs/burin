# System-prompt assembly: one framework

This document is the map of how the Burin agent's system prompt is built, why it
was confusing, and the single framework we are converging on. It doubles as the
slot-schema contract that the prompt-size and feedback-envelope lanes target.

## TL;DR

- There is **one** live assembler for the main agent: the unified loop
  (`lib/runtime/agent-loop.harn::build_system_prompt_parts_for_turn`), reached
  through `mode/auto.harn`. It is the meter surface.
- A **second, legacy** assembler (the builder/context world,
  `lib/context/builder-shards/system-prompt.harn::builder_build_system_prompt`
  → `@partials/agent-base-system.harn.prompt`) is still live **for the IDE's
  ask and research modes only**.
- The two diverge in persona, response-protocol source, and grounding wording.
  That divergence — plus a flat `partials/` directory mixing fragments from both
  worlds — is the confusion. The target is **one assembler, named slots,
  one voice**, with the builder world cut over and deleted.

## What is happening today (three frameworks)

| Framework | Entry | Persona | Response protocol | Used by |
| --- | --- | --- | --- | --- |
| **Unified loop** — `build_system_prompt_parts_for_turn` | `mode/auto` → `run_turn` | `unified_loop_persona_header()` ("the Burin assistant, the Burin Code coding agent") | **Harn stdlib** injects `## Response protocol` (`tool_contract_text_response_protocol.harn.prompt`) | TUI (all modes); IDE agent/plan/architect |
| **Builder / question** — `builder_build_system_prompt` → `agent-base-system.harn.prompt` | `mode/ask` → `question.harn` | `agent-base-system` "senior engineering partner" (was **"Ness"**) | **Burin partial** `response-protocol.harn.prompt` | IDE **ask** mode only |
| **Research / bootstrap** | `mode/research`, `mode/bootstrap` | own prompts | — | IDE research / no-project |

Host routing that keeps the builder world alive
(`Sources/BurinApp/Services/Conversation/ConversationManager+PipelineResolution.swift`):

```text
chatMode .ask       -> mode/ask       (builder world)
chatMode .research  -> mode/research  (research world)
!hasProjectOpen     -> mode/bootstrap (bootstrap world)
.plan/.architect/.agent -> mode/auto  (unified loop)
```

The TUI always runs `mode/auto` (default `pipelineName`, `AgentPipelineConfig.swift`).

### Live vs. dead partials

`partials/` is flat, so fragments look uniformly authoritative, but reachability
splits by framework. Reachable from the **unified loop**:
`grounding.harn.prompt`, `agent-web-tools.harn.prompt`,
`user-language-directive.harn.prompt`. Reachable **only through the IDE-ask
builder world** (via `{{ include }}` inside `agent-base-system.harn.prompt` /
`fix-system.harn.prompt` / `tool-examples.harn.prompt`):
`agent-base-system`, `agent-behavior`, `task-ledger`, `safety-and-privacy`,
`ambient-context`, `response-protocol`, `tool-call-syntax`, `verification`,
`dependency-discipline`, `edit-action-catalog`, `edit-examples-*`,
`plan-json-schema`, `tool-examples`, `planner`.

**Reachability is by include-graph AND by-filename host invocation.** Hosts call
pipelines by filename (Swift `LightweightPipelineRunner` in-process; the TUI via
a `harn` child subprocess; `pipelineName` selectors; `oneshot/*`). Grep all three
host surfaces (`Sources/BurinApp` + `Sources/BurinCore` Swift, `crates/burin-tui`
incl. `burin headless`, `server/`) before declaring anything dead.

## What should happen (one framework)

**One assembler. Mode differences are data, not a second assembler.**

```text
assemble_system_prompt(mode, ctx) -> { preamble, body, appendix }
```

Each mode supplies a **slot-config** (which overlay slots compose and with what
content). If a mode needs a different skeleton, that is a slot-config row — never
a fork. Persona/voice comes from `lib/agent/identity.harn` for every mode; no
Swift/Rust code hand-carries persona strings.

### Slot schema (v0) — ordering IS the prefix-stability invariant

The assembler **enforces** slot order so no future contributor can silently break
prompt caching. This makes the #3183 cache win structural instead of a
default-OFF flag.

**Stable prefix** (cacheable, byte-identical turn-to-turn), emitted first, in
order:

1. **persona** — `unified_loop_persona_header()` / identity const
2. **grounding contract**
3. **deliverable / operating directives**
4. **mode overlay** — flag-resolved but frozen per run
5. **Harn-injected** — tool schemas + tool-calling contract + response protocol
6. **language directive** — session-stable
7. **tool-call discipline footer**

**Per-turn body** (the `body` slot, between the stable preamble and appendix):

- workspace outline / bootstrap listing
- recent-activity / temp-file names
- goal pin, prompt-librarian, pattern-learning signals
- working-set reminders, per-turn context

An `agent.prefix_stabilization` arm once relocated this body into a late
user-content message so the composed system prefix would be byte-stable. The
2026-08-29 context census measured the composed prefix already byte-stable in
45 of 46 lanes, so the arm was deleted rather than flipped; see
[Context assembly](../design/context-assembly.md).

### Fail-closed stability enforcement (OSS-hardened)

Ordering alone is not enough — the classic failure is a volatile token *leaking*
into a stable slot's rendered bytes, which silently kills the cache from that
byte onward (prefix caching is an **exact byte** match). Peers shipped exactly
this: Cline duplicated `cwd` across four sections and left ~320 of ~8000 tokens
cacheable ([cline#9823]); Aider measured a 7% → 74% hit-rate swing from removing
one dynamic value from the prefix. So the assembler enforces, not just orders:

- Every slot carries an explicit **stability class** (`stable` / `volatile`).
- **Single-home** every volatile value (cwd, workspace root, branch, session id,
  date/clock, uuids) in exactly one `volatile` slot.
- The assembler **fails closed**: it scans each `stable` slot's *rendered bytes*
  for known volatile tokens and throws if one appears. Mechanically banned in
  `stable` slots: clocks/`Date.now`, uuids/request-ids, unsorted-key JSON,
  per-user tool sets, and flag-conditional sections (every flag combo is a
  distinct prefix).
- **Tools sit above system** in the cache-invalidation hierarchy
  (tools → system → messages): a tool add/remove/**reorder** nukes the whole
  cache ([anthropic-caching]; Claude Code measured ~100K cached tokens rewritten
  on a mid-session tool toggle, [cc#27048]). Serialize tools **name-sorted** and
  keep the tool set constant per session; mid-session changes **append**, never
  patch the prefix.

### Target folder structure

```text
pipelines/
  lib/agent/identity.harn        # product name + persona wording (one source)
  partials/system/               # LIVE stable-prefix fragments, one per slot
    persona.harn.prompt
    grounding.harn.prompt
    operating-directives.harn.prompt
    discipline-footer.harn.prompt
  partials/system/overlays/      # per-mode overlay fragments (slot 4)
  partials/system/README.md      # the live assembly order + Harn-owned slots
```

Harn continues to own slot 5 (tool schemas, tool-calling contract, response
protocol) — Burin never restates it.

## Ownership boundary (do not cross)

- **Burin** owns slots 1–4, 6–7 (persona, grounding, operating directives, mode
  overlays, language directive, discipline footer) and the assembler topology.
- **Harn** owns slot 5. If Burin's preamble restates the completion sentinel,
  tool-call contract, or operating guidance, that is a dedup bug — remove it.

## Cutover plan (staged, safe)

1. **Identity single-source** *(shipped)*: `lib/agent/identity.harn`; the
   unified-loop header is sourced from it **byte-identically**; "Ness" is retired
   from the IDE-ask persona.
2. **Route IDE ask onto the unified loop** *(shipped)*: `.ask → mode/auto`; delete
   `mode/ask.harn` + `question.harn`. The builder/question world becomes
   product-dead.
3. **Byte-stability guard** (next): a golden-snapshot over the rendered agent-loop
   prefix, so every prompt change is a reviewable diff and the IDE-mode cutovers
   ship without eval spend. The generic `assert_snapshot` primitive lands in Harn
   `std/testing` (Harn owns reusable test infra); Burin consumes it. See "the
   guard" below.
4. **Orphaned-partial lint**: a `lint:harn` gate that walks live pipeline entry
   points (include-graph **and** by-filename host seams — Swift
   `LightweightPipelineRunner`, TUI child subprocess, `pipelineName` selectors,
   `oneshot/*`) and flags any unreachable `.harn.prompt`.
5. **Dead-code sweep**: delete the now-dead builder cluster
   (`builder_*_system_prompt`, `agent-base-system.harn.prompt` + its exclusive
   partials) and repoint the pipeline tests that still exercise it. No shims.
6. **The assembler + slot reorg**: introduce `assemble_system_prompt` with the
   fail-closed slot schema above; move live fragments into `partials/system/`.

### The guard (byte-snapshot + live cache assertion)

A static byte-snapshot of the rendered prefix is deterministic by construction
(the assembler has no nondeterministic inputs) and makes every prompt change a
reviewable golden diff — updated only via an explicit snapshot-accept in review.
But a byte diff **cannot** see on-wire cache no-ops (a breakpoint that silently
fails to land on tool-loop messages re-bills ~2× — [hermes#57845]; OpenAI-compat
routes can drop `prompt_cache_key`). So pair the byte-snapshot with a **live
cold/warm cache-counter assertion** (fire the same prefix twice, assert
`cache_read` actually moves). Prior art ships only the cold/warm check; the
static byte-signature guard is ours to add.

### Discipline

- **Land freely, gate credit.** Well-reasoned direct prompt-byte cutovers are
  welcome outside an active measurement window; the byte-snapshot makes them
  visible and the next baseline's regression gate is the safety net. What needs
  the meter is *claiming* a convergence improvement (paired N≥5, CI lower bound
  `> 0`) — not landing. During a baseline-cohort window, prompt-byte merges to
  the agent surface queue or ride a flag.
- IDE-only modes (ask/research/bootstrap) are **not** on the meter surface and
  cut over independently — keep that diff mode-scoped so it ships on its own.

## Sources

OSS/SOTA prefix-cache footgun sweep (each verified at source):

- [anthropic-caching]: <https://github.com/anthropics/skills/blob/main/skills/claude-api/shared/prompt-caching.md>
- [cline#9823]: <https://github.com/cline/cline/discussions/9823> — cwd duplicated across 4 sections; single-home fix.
- [cc#27048]: <https://github.com/anthropics/claude-code/issues/27048> — mid-session tool toggle rewrote ~100K cached tokens.
- [hermes#57845]: <https://github.com/NousResearch/hermes-agent/issues/57845> — breakpoint no-op on tool-loop messages, ~2× re-bill.
- Aider caching guide (7% → 74% hit-rate from removing dynamic prefix content): <https://aider.chat/docs/usage/caching.html>
