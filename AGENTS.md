# AGENTS.md

Burin is one coding workbench projected through a native macOS IDE, a cross-platform TUI, and
headless execution. `BurinApp` is macOS-only; BurinCore, the Harn integration, the daemon, the TUI,
and the supporting packages run on macOS, Linux, and Windows.

`CLAUDE.md` is a symlink to this file. Edit `AGENTS.md` only. Scoped directories carry their own
guidance. For build and pull request steps see [CONTRIBUTING.md](CONTRIBUTING.md). The reasoning
behind these rules is in [Engineering principles](docs/engineering-principles.md).

## Product contract

- The IDE, the TUI, and headless are projections of one product, not parallel control planes.
- The main path must say what will happen, show meaningful progress, accept stop and steer controls,
  recover from representative failure, and produce inspectable evidence.
- Treat control words as events. Do not continue stale work after an accepted stop or steer.
- Use plain product vocabulary in primary UI; keep protocol and model jargon in traces and diagnostics.
- A screenshot proves presentation, not workflow behavior. A spinner proves animation, not
  liveness. A test count proves inventory, not a product claim.

## Ownership

- Main flow: `BurinApp` or `crates/burin-tui/`, then the Harn VM, host builtins, and
  `CoreToolExecutor`.
- Harn owns orchestration, workflow policy, transcript lifecycle, context assembly, replay
  primitives, delegated-worker lineage, capability policy, and ACP/A2A/MCP vocabulary.
- Burin owns native interaction, editor and product facts, approval presentation, concrete
  mutations, undo and redo, product persistence, and Burin-only wording.
- Deterministic reusable capabilities belong in Harn or `harn-hostlib`. Product-specific facts and
  native effects belong in Burin host adapters.
- Validate and default once at the seam that owns a shape. Consumers trust the typed contract.
- A file both Swift and Rust write is a schema contract in both directions. Decoders ignore unknown
  keys, so a field one surface adds is dropped the next time the other surface re-encodes the
  document. Add a field to both schemas, or never re-encode the whole document.
- Harn-generated protocol artifacts are authoritative. Burin vendors projections; it does not
  hand-maintain parallel wire enums or parsers.

## Repository map

- `Sources/BurinApp/`: native macOS IDE and app-only services.
- `Sources/BurinCore/`: cross-platform agent runtime, Harn bridge, tool executor, providers, daemon,
  and bundled resources.
- `crates/burin-tui/`: Rust TUI and headless binaries with the Harn runtime linked in-process.
- `Sources/BurinCore/Resources/pipelines/`: Harn modes and libraries.
- `Sources/BurinCore/Resources/pipeline-tests/`: Harn product regressions.
- `editor-extension/`, `apps/`: integrations.
- `docs/`: tutorials, how-tos, reference, and explanation.

## Authoritative artifacts

- Tool semantics come from `pipelines/lib/tools/annotations.harn`, not IDE bridge heuristics.
- Provider and model support comes from the generated catalog. Do not hard-code routing in a host.
- User settings use the shared camelCase `~/.burin/config.json`. Hosts resolve settings outside the
  Harn sandbox and inject typed pipeline input; pipelines must not read `~/.burin` directly.
- Prompt behavior belongs in `.harn.prompt` assets or the owning Harn module, never in hard-coded
  Swift or Rust prompt prose.

## Verification

- Start with the narrowest test through the owning interface, then run the changed surface's checks.
- Match evidence to the claim: a deterministic regression needs an exact repro; stochastic behavior
  needs repeated trials.
- Prove product claims on the main path: exercise the default path and observe progress, controls,
  recovery, and terminal evidence.
- Do not hand-edit generated artifacts; change the source and rerun its generator.
