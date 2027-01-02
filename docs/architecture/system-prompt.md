# How the system prompt is assembled

One function builds the system prompt of the main agent:
`build_system_prompt_parts_for_turn` in
`Sources/BurinCore/Resources/pipelines/lib/runtime/agent-loop.harn`. Every chat
mode of the IDE and the TUI reaches it through `mode/auto.harn`. The modes
differ in the text and tools they supply, not in the code that assembles them.

Paths below are relative to `Sources/BurinCore/Resources/pipelines/`.

## Order of the parts

The function returns three parts, which the model receives in this order.

| Part | Content, in order | Changes during a session |
| --- | --- | --- |
| `preamble` | persona, grounding contract, deliverable directive, mode text | only with the mode or the settings |
| `body` | project context from `lib/context/bootstrap.harn`, web tool guidance, prompt librarian, learned patterns, session inputs | may change every turn |
| `appendix` | reply language directive, tool-call discipline footer | only with the settings |

`mode_overlay_lines` supplies the mode text for agent, plan, ask, architect and
review. The prompt files it renders are in `mode/`.

The experiment flag `agent.experiment_prompt_variant` can replace the whole
prompt with a known bad one. It exists to prove that an eval reaches the prompt.

## Who owns which text

- `lib/agent/identity.harn` owns the product name and the persona.
- `lib/agent/prompt-floor.harn` owns the persona, grounding, deliverable and
  footer segments and the ordered directives at the end of the agent mode text.
  The main agent and delegated workers both take them from there. A worker gets
  the directives that fit the tools it has.
- `lib/context/builder-shards/system-prompt.harn` holds the wording of the
  directives; `lib/runtime/agent-prompt-nudges.harn` decides which ones apply.
- Harn owns the tool schemas, the tool-call contract and the response protocol.
  Burin's text does not restate them.

Swift and Rust code carries no prompt text.

## Prefix stability

Providers cache a prompt by its exact leading bytes. One changed byte near the
start makes everything after it uncached. For that reason text that changes
between turns belongs in `body`, never in `preamble`: dates, branch names,
session ids, file lists.

`test_prompt_floor_main_lane_cache_prefix_digest` pins the bytes of the
agent mode's `preamble` and `appendix`. A deliberate change to either updates
the digest in the same commit. The test does not show that a provider served the
prefix from its cache; only the cache counters of a real run show that.

[Context assembly](../design/context-assembly.md) describes what goes into the
body and how stable the served prompt was when measured.
