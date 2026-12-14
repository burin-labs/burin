# Bundled skill cards

One directory per card, each holding a `SKILL.md` (frontmatter + body). Cards
are short activation hints injected into the agent system prompt; the full body
is promoted on `load_skill`. The bundled registry auto-discovers every
`SKILL.md` here, and tests pin the set — so adding a card is not just a new
directory.

To add or change a card, keep four touchpoints in sync (all fail `harn test` on
drift) and follow the editing/validation rules. Both are documented once, in:

- the repo `AGENTS.md` -> `Prompt and behavioral-attribute evolution`, and
- the `harn-prompt-evolution/SKILL.md` card (itself an example).

Do not re-teach a tool-call format in a card body; the runtime-owned tool-call
contract overrides prompt/card text.
