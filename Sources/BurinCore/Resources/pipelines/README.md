# Burin Harn pipelines

This tree is Burin's agent behavior, authored as Harn (`.harn`) modules and
Liquid prompt templates (`.harn.prompt`). Behavior is defined here, not
hardcoded in Swift/Rust. To change how the agent behaves, edit the owning asset
and run the gates (`pnpm run lint:harn`, `pnpm run test:harn`). See the
`Prompt and behavioral-attribute evolution` section of the repo `AGENTS.md` and
the `harn-prompt-evolution` bundled skill card for the editing + validation
rules.

## Where the system prompt comes from

- **Live assembler**: `lib/runtime/agent-loop.harn` — the in-process unified
  loop. It builds each turn's system prompt from
  `lib/context/bootstrap.harn::render_bootstrap_section` PLUS the flag-gated
  behavioral directive lines it imports from
  `lib/context/builder-shards/system-prompt.harn` (read-economy, act-don't-narrate,
  anchor-disambiguation, paired-reasoning, tool-use-calibration,
  anti-trivialization). These directives ARE the "behavioral attributes" — each
  is a `.harn` function behind a feature flag with a default variant.
- Workflow stages use typed evidence and artifact builders under
  `lib/context/compose/` and `lib/context/builder-shards/`. The superseded
  agent/task context assembler and its verification sheets have been removed.
  Change the live bootstrap or loop directives to change the agent's context.
- `lib/context/` holds the surrounding context assembly: bootstrap section,
  skill activation (`skill-activation.harn`, `skill-task-intent.harn`), prompt
  format, learned context, output style, and per-area `.harn.prompt` partials.
- `partials/` holds shared Liquid prompt fragments (edit-action catalog,
  grounding, dependency discipline, language examples) included during assembly.
- `.harn.prompt` files are **Liquid** templates (variables, `if`/`for`,
  includes) with NO function calls — compute in `.harn`, pass values in.

## Top-level map

- `mode/` — entry modes and the dispatcher (`dispatcher.harn`, `auto.harn`,
  `bootstrap.harn`, `research.harn`, `evaluator.harn`) that pick how a turn runs.
- `agent/` — the core agent loop (`loop.harn`) and sitrep.
- `workspace/` — per-session workspace lifecycle: scan, setup, env, skills,
  teardown, context profile.
- `lib/` — the reusable libraries the modes compose:
  - `runtime/` — the live agent loop (`agent-loop.harn`, the assembler above),
    LLM caller, failure attribution.
  - `context/` — bootstrap section, skill activation, behavioral directives
    (`lib/context/builder-shards/system-prompt.harn`), context budget.
  - `host/` — host-capability adapters (editor/product facts Harn asks Burin
    for); `adapter.harn` carries `BUNDLED_SKILL_IDS`.
  - `skills/` — bundled `SKILL.md` cards (one dir per card).
  - `lang/` — the language catalog (no per-language prompt logic lives outside).
  - `tools/`, `grounding/`, `knowledge/`, `index/`, `types/` — tool
    annotations, grounding facts, code knowledge, code index, shared typed
    contracts.
- `oneshot/` — single-shot pipelines (code review, inline edit, ghost text,
  notification summary, CLI help) with their own `*-system.harn.prompt`.
- `eval/` — eval-facing pipeline glue. `pr/`, `captain/`, `subagents/`,
  `session/`, `personas/`, `workflow/`, `health/`, `infra/`, `auth/`,
  `path-metadata/`, `knowledge/`, `data/` — the remaining product surfaces.

## Tests

Pipeline tests live in `../pipeline-tests/tests/`. Prompt/skill coverage:
`test_turn_economy_nudges.harn` and `test_bootstrap_project_rules.harn`
(behavioral directives + bootstrap section), `test_user_language_directive.harn`
(prompt content),
`test_skill_injection.harn` (card activation),
`test_bundled_skill_fallback.harn` (bundled-card registry sync),
`test_tracked_flag_reachability.harn` (flag wiring), plus
`../../../../scripts/tests/test_prompt_fleet_report_harn.harn`. Run one file
with `pnpm run test:harn:file -- <repo-relative-test.harn>`.
