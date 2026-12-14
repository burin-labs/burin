# Burin Harn pipeline guidance

- Before editing `.harn`, run `harn skill list --json` and fetch the narrowest
  relevant guide with `harn skill get <name> --full`.
- Keep orchestration, context, retry/verify/repair, completion, transcript, and
  reusable agent behavior in Harn. Host adapters supply product facts/effects.
- Static behavior is authored in `.harn.prompt` template assets. They use
  Harn's `{{ if }}`/`{{ for }}` tags; Liquid `{% %}` tags reach the model as
  literal text. Compute dynamic values in `.harn` and pass them in.
- Bare tool-name warnings opt out per-line with
  `tool-name-lint: ignore-next-line — reason` or a bounded
  `ignore-start`/`ignore-end` region. Whole-file ignore is forbidden. Unknown
  tool names and parameters stay checked.
- The live assembler is `lib/runtime/agent-loop.harn`; do not change the legacy
  builder and assume live behavior changed.
- The runtime registry owns tool contracts. Training audits consume its generated
  `lib/tool-contracts` catalog and the runtime's pure name normalizer. Do not
  scrape source names or re-teach a tool-call syntax in prompts.
- Feature flags and user settings arrive in typed `runtime.pipeline_input`.
  Never read `~/.burin` from a sandboxed pipeline.
- Shipping modes disable the model completion judge in
  `lib/runtime/agent-loop-completion-policy.harn`. Deterministic verification
  and review receipts remain owned by that policy. Independent action review
  and eval rubric grading own their model routing separately. Eval startup
  freezes each case's complete pipeline input before launching workers.
- A bundled skill change must keep its registry, tag activation, task-intent,
  and fallback expectation projections synchronized.
- Prefer one structural policy over repeated prompt nudges. Put stop, steer,
  recovery, and terminal state in runtime behavior.
- Run `pnpm run lint:harn`, the narrow
  `pnpm run test:harn:file -- <test.harn>`, then `pnpm run test:harn`.
- Use the meter stick for credited agent-quality changes; one headless run is a
  smoke read only.
