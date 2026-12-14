---
name: harn-prompt-evolution
short: "Evolve Burin's own agent system prompts and behavioral attributes: find the right prompt/shard, edit it, and validate the drift + fleet + flag gates before shipping."
description: Use this skill when changing Burin's agent system prompt, prompt partials, behavioral directives/attributes, feature-flag-gated nudges, or bundled skill cards under Sources/BurinCore/Resources/pipelines.
when-to-use: The task mentions the system prompt, a prompt file, a behavioral attribute or directive, a `.harn.prompt` template, a builder shard, a prompt nudge/flag, or a bundled skill card.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["read", "edit", "write", "git", "run", "verify", "glob", "search"]
---

# Harn prompt evolution

Burin's agent behavior is authored as Harn prompt assets, not hardcoded in
Swift/Rust. Change behavior by editing the owning asset, then validate the
gates that pin those assets.

## Where behavior lives

- **Static prompt text** — `Sources/BurinCore/Resources/pipelines/**/*.harn.prompt`.
  These are **Liquid templates**: double-brace variable substitution, `if`/`for`
  tags, and partial includes only. They render through `render_prompt`; they
  CANNOT call `.harn` functions or reference tools. Put logic in a `.harn`
  module and pass the result in as a Liquid variable.
- **Dynamic / flag-gated directives** — `lib/context/builder-shards/system-prompt.harn`.
  Behavioral attributes are `.harn` functions that return a directive string:
  read-economy, act-don't-narrate, anchor-disambiguation, paired-reasoning,
  tool-use-calibration, and anti-trivialization. A feature flag with a default
  variant gates each one. For example, `read_economy_nudge_directive()` sits
  behind `agent.read_economy_nudge`, default `on`. This is where a dogfood
  scenario edits behavior.
- **Who assembles the prompt** — the LIVE in-process loop
  `lib/runtime/agent-loop.harn` composes each turn's system prompt from
  `lib/context/bootstrap.harn::render_bootstrap_section` plus the directive
  functions above. Workflow stages compose typed evidence and artifacts through
  `lib/context/compose/` and the remaining builder helpers. Confirm a directive
  reaches `agent-loop.harn` before trusting a flag flip; the superseded parallel
  context assembler has been removed.
- **Prompt partials** — `partials/*.harn.prompt` (edit-action catalog, grounding,
  dependency discipline, language examples) and per-area `.harn.prompt` under
  `lib/context/`, `mode/`, and `oneshot/`.
- **Bundled skill cards** — `lib/skills/<id>/SKILL.md` (this file is one). Cards
  are short activation hints; the full body is promoted on `load_skill`.

## Editing rules

- Edit the **most specific owner**. A one-line behavior change is usually one
  directive string in `builder-shards/system-prompt.harn` or one line in a
  `.harn.prompt`, not a new mechanism.
- Prompts must generalize across languages — no per-language prose or hardcoded
  language logic. Language facts come from the catalog/scanner, not the prompt.
- The runtime-owned tool-call contract (Harn) overrides older prompt text. Do
  not re-teach a tool-call format in a prompt; the corpus/annotations own it.
- Changing a **flag-gated** directive's DEFAULT variant is a wiring change, not
  just a prompt edit. Keep the default in the shard in agreement with
  `scripts/lib/eval-flag-overlay.harn::base_flag_variants`, and follow the
  tracked-flag wiring. A default-OFF flag needs every wiring edit, or the
  treatment is inert. A pure additive prompt nudge behind an existing flag
  lands freely;
  the meter gates the CREDIT for a behavior change, not the byte cutover.

## Adding or changing a bundled skill card

Four touchpoints stay in sync (all fail `harn test` if they drift):

1. `lib/skills/<id>/SKILL.md` — the card, with the frontmatter shape above.
2. `lib/host/adapter.harn` `BUNDLED_SKILL_IDS` — add `<id>`.
3. `lib/context/skill-activation.harn` `TAG_SKILL_MAP` — add `tag -> <id>`.
4. `lib/context/skill-task-intent.harn` `TASK_INTENT_RULES` — a rule mapping
   task keywords to that tag (task-intent activates a card even with no repo
   marker). Language cards come from the catalog instead of a hand row.

Then update `EXPECTED_BUNDLED_SKILLS` in
`pipeline-tests/tests/test_bundled_skill_fallback.harn`.

## Sharp edges

- `harn fmt` **hoists** a `//` comment sitting on a struct/type field onto the
  NEXT item. Document a field at its compute/use site, not above the field.
- `.harn.prompt` is Liquid with NO function calls (above) — a function call
  inside a double-brace substitution silently renders empty. Cards and prompt
  files are themselves Liquid-rendered, so keep live Liquid tag/substitution
  tokens out of prose; wrap any literal example in a raw block.
- Prompt-content tests live in
  `Sources/BurinCore/Resources/pipeline-tests/tests/`:
  - `test_turn_economy_nudges.harn` and `test_bootstrap_project_rules.harn` —
    behavioral directives and the bootstrap section.
  - `test_user_language_directive.harn` — prompt content.
  - `test_skill_injection.harn` — card activation.
  - `test_tracked_flag_reachability.harn` — flag wiring.
  - `scripts/tests/test_prompt_fleet_report_harn.harn`.

  Add or extend the matching test when you change the asset it covers.

## Validate

- `pnpm run lint:harn` — runs the ~20 drift/lint/check gates (prompt-asset drift,
  skill-card sync, flag reachability) concurrently. Fetch Harn first if missing.
- `pnpm run test:harn:file -- <repo-relative-test.harn>` — one prompt/skill test
  while iterating; `pnpm run test:harn` for the full pipeline suite before
  finishing.
- `pnpm run eval:prompt-fleet` — render/run the code-mode prompt fleet for
  prompt-fleet surfaces.
- Manual behavior read: run one headless session against a local model, with
  `./scripts/run-eval.sh <scenario> --model <local>` or `burin headless`. Read
  the rendered system prompt and transcript to confirm the attribute changed as
  intended. N=1 is a smoke read, not convergence evidence.
- `pnpm run lint:md` for the card/doc text itself.
