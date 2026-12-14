# Assistant prefill

Assistant-response prefill is the wire-level lever where the request carries a
final `role: "assistant"` turn whose content the model continues from. Done
right, it pins the next response into a tight output shape — a `<done>` tag, a
`<tool_call>` opener, or the first character of a JSON schema — without
relying on the model's prose discipline.

## Capability-gated, never provider-string-gated

Different models support prefill at very different fidelities:

- **Anthropic Claude (pre-4.6)** treats the prefill as load-bearing first-class
  text and is the lever's prime target. The matrix marks these with
  `supports_assistant_prefill = true`.
- **Anthropic Claude 4.6+ / Opus 4.7** deprecated the surface. Harn's adapter
  silently drops the prefill at request time; the matrix correctly marks them
  `false`.
- **OpenAI / Azure / Gemini** ignore the prefill or — worse — echo it back as
  fresh output. The matrix marks them `false` so Burin's Harn pipeline never
  sends a trailing assistant turn to a provider that would mishandle it.
- **vLLM-style local servers** can accept it via `add_generation_prompt: false`
  but quality varies; only opt them in via the harn matrix when verified.

The single source of truth is Harn's per-model `supports_assistant_prefill`
capability, exposed via `provider_capabilities(provider, model)`. Burin never
checks provider strings — that's the discipline this lever was rebuilt around,
together with harn's capability-adaptive prompt rendering.

## API

Everything is centralized in
[`Sources/BurinCore/Resources/pipelines/lib/runtime/prefill.harn`](../Sources/BurinCore/Resources/pipelines/lib/runtime/prefill.harn):

| Function | Use it when |
| --- | --- |
| `assistant_prefill_supported()` | Direct boolean check; rarely needed — prefer the wrappers below. |
| `gated_prefill_text(prefill)` | You have the raw prefill string and want it back when supported, `""` otherwise. |
| `with_prefill(verdict, prefill)` | Adding a prefill to a post-turn callback verdict dict (the `lib/runtime/workflow/stage-policies.harn` brevity nudges). |
| `with_call_prefill(opts, prefill)` | Adding a prefill to `llm_call` / `llm_call_structured` options. |
| `json_schema_prefill_opener(schema)` | Map an object/array schema to its natural opener (`{` or `[`); returns `""` for scalars. |
| `with_structured_prefill(opts, schema)` | Combined helper: only adds an opener when both the schema has one and the active model supports prefill. Used by `lib/runtime/llm-caller.harn::cached_structured_call` so every read-heavy structured turn on a supporting model opens directly on the JSON. |

All wrappers degrade to a clean no-op when the active model is unknown or
declares `supports_assistant_prefill = false`, so call sites stay free of
`if provider == "..."` ladders.

## How it flows through Harn

Harn's agent loop handles assistant prefill in two places:

1. **Direct `llm_call*` / structured calls.** The `prefill` option on
   `llm_call(prompt, system, opts)` and `llm_call_structured(prompt, schema,
   opts)` is extracted in `helpers/options.rs` and threaded down to provider
   adapters (`providers/anthropic.rs`, `providers/openai_compat.rs`). Anthropic
   appends it as a trailing `role: "assistant"` message; openai-compat appends
   plus sets `chat_template_kwargs.add_generation_prompt = false` so vLLM-style
   servers continue from the prefill instead of starting a fresh turn.
2. **Agent loop post-turn callbacks.** Burin's post-turn callbacks (e.g.
   `burin_post_turn_callback`, `burin_self_verifying_post_turn_callback`)
   return `{message, prefill}` verdict dicts. `std/agent/postturn.harn` merges
   the prefill into the next turn's `llm_options.prefill`. The standard
   `llm_options` extraction then takes the same path as a direct `llm_call`.

The bridge-aware tests in
[`tests/test_prefill.harn`](../Sources/BurinCore/Resources/pipeline-tests/tests/test_prefill.harn)
pin the capability-gate behavior end-to-end (anthropic pre-4.6 → prefill
materializes; openai / claude 4.6+ / no model selected → prefill is dropped).

## When to add a new prefill

- **Yes:** the model is wandering into prose before a deterministic shape that
  the runtime already knows (a JSON opener, a sentinel tag, a tool-call opener),
  and the failure mode is "first-token ambiguity," not "the model doesn't know
  what to do." Wrap with `with_prefill` / `with_call_prefill`.
- **No:** the goal is correctness enforcement. Prefill is a brevity / format
  anchor, not a safety net. Use a verdict's `message` field, a system-prompt
  rule, or a runtime gate for correctness.
- **No:** the prefill would need provider-string gating ("only on OpenAI but
  not Gemini"). That's a sign the lever doesn't generalize; either it's a
  feature flag (capability) or it's not the right lever.
