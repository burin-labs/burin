# Burin documentation map

Pages follow the four [Diátaxis](https://diataxis.fr/) types: tutorials,
how-to guides, reference, and explanation. The rules for writing them are in the
[house style guide](style-guide.md).

## Get started

- [First run](FIRST-RUN.md): from nothing to a first agent session in your own
  repository.
- [Local MLX models](local-mlx.md) and the [local agent server](local-agent-server.md)
  for running without a cloud provider.

## Complete a task

- [Customize Burin](customization/) with modes, prompts, and settings.
- [Hooks](hooks.md) run your own commands at agent lifecycle points, in the Mac app only.
- [Imports](imports.md) bring settings and history in from other tools.
- [Editor extension](editor-extension.md) connects VS Code to Burin.

## Look up a contract

- [Engineering principles](engineering-principles.md)
- [Headless CLI reference](headless-cli-reference.md), generated from the
  argument parser, and the [headless CLI guide](tui-headless-cli.md)
- [Permission policy](permission-policy.md)
- [Provider catalog](provider-catalog.md)
- [Feature flag snapshot contract](design/feature-flag-snapshots.md)
- [Burin tool contracts](../Sources/BurinCore/Resources/pipelines/lib/tool-contracts/README.md)
- [Reference pages](reference/)

## Understand a design

- [System prompt](architecture/system-prompt.md)
- [Context assembly](design/context-assembly.md)
- [Event presentation](event-presentation.md)

Design records under `docs/design/` may describe a decision that is not yet
shipped; each states its lifecycle near the title.
