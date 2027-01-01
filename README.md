# Burin

Burin is a coding agent workbench. One agent runtime, built on the
[Harn](https://github.com/burin-labs/harn) language, drives three surfaces:

- `burin`, a terminal UI written in Rust, for macOS, Linux, and Windows;
- `burin headless`, the same agent for scripts and CI;
- a native macOS IDE written in SwiftUI and AppKit.

You bring your own model: a provider API key or a local model server. Burin is a
free hobby project with one maintainer. It has no paid plan, account, or hosted
service, and support is best effort.

## What it does

- **Agent.** Plans, edits files, runs commands, and checks its work, with an
  approval prompt before risky actions, stop and steer controls, context
  compression, and a per-session cost cap.
- **Models.** Anthropic, OpenAI, OpenRouter, Fireworks, Together, Hugging Face,
  Vercel AI Gateway, Ollama, and OpenAI-compatible local servers such as vLLM,
  SGLang, and llama.cpp.
- **Editor (macOS IDE).** LSP completions, go to definition, references,
  rename, diagnostics, git gutter, split editors, a PTY terminal, git status,
  commit, diff and blame, and project search.
- **MCP.** Connects to Model Context Protocol servers: tools, resources, and
  prompts.

## Install from source

There are no prebuilt downloads. Build either surface from a clone.

### Terminal UI and headless (macOS, Linux, Windows)

Prerequisite: the Rust toolchain pinned in
`crates/burin-tui/rust-toolchain.toml` (rustup installs it on first build).

```bash
git clone https://github.com/burin-labs/burin.git
cd burin
./scripts/fetch-harn.sh          # installs the Harn runtime pinned in .harn-version
make build                       # builds crates/burin-tui
crates/burin-tui/target/debug/burin --version
crates/burin-tui/target/debug/burin
```

`make build` produces a debug build. For an optimized binary run
`make build ARGS=--release` and use `crates/burin-tui/target/release/burin`.
`burin headless help` lists the scripting commands; the stable contract is in
[docs/tui-headless-cli.md](docs/tui-headless-cli.md).

### macOS IDE

Requires macOS 14 or later, Xcode with Swift 6.2 or later, and the Rust toolchain: the
IDE links the Rust host core from `crates/burin-tui`.

```bash
./scripts/fetch-harn.sh
make app                         # build "Burin Code.app"
open "Burin Code.app"
```

To work on the IDE, `make swift-build` makes an unoptimized build at
`.build/debug/burin`, and `make swift-test` runs the Swift tests.

Use `make` for the first build. One grammar package fetches a
submodule from an SSH address, and `make` maps it to HTTPS. A plain
`swift build` or opening the package in Xcode fails at that point unless you
have a GitHub SSH key.

## Set up a model (bring your own key)

Burin reads provider keys from, in order: the process environment, the
project's `.env`, and `~/.burin/.env`. Pick one:

```bash
export ANTHROPIC_API_KEY=sk-ant-...                      # this shell only
printf 'OPENAI_API_KEY=sk-...\n' >> ~/.burin/.env       # every launch
cp .env.example .env                                     # this project; edit the file
```

Inside the TUI, `/keys set <provider>` stores a key at a masked prompt and
`/model` picks a route. To run fully local, install [Ollama](https://ollama.com),
pull a model, and choose it with `/model local`.

Keys stay on your machine, and model requests go directly from Burin to the
provider you configured. [docs/FIRST-RUN.md](docs/FIRST-RUN.md) walks through the first
session.

## Documentation

- [Documentation map](docs/README.md)
- [Headless CLI reference](docs/tui-headless-cli.md)
- [Permission policy](docs/permission-policy.md)
- [Provider catalog](docs/provider-catalog.md)
- [Hooks](docs/hooks.md)

## Repository layout

```text
Sources/BurinApp/       native macOS IDE
Sources/BurinCore/      cross-platform agent runtime, Harn bridge, tool executor
Sources/BurinCore/Resources/pipelines/   the agent's Harn modes and libraries
crates/burin-tui/       Rust terminal UI and headless binaries
editor-extension/       VS Code extension
docs/                   tutorials, how-to guides, reference, and design notes
```

## Report a problem

Open an [issue](https://github.com/burin-labs/burin/issues) for a bug or a
question. Report a security problem privately, as the
[security policy](https://github.com/burin-labs/burin/security/policy) describes.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for build and test commands and the pull
request format, and [AGENTS.md](AGENTS.md) for the engineering rules.

## License

Burin is licensed under either of [Apache License, Version 2.0](LICENSE-APACHE)
or [MIT license](LICENSE-MIT), at your option. Unless you explicitly state
otherwise, any contribution you intentionally submit for inclusion in Burin, as
defined in the Apache-2.0 license, is dual licensed as above, without any
additional terms or conditions.

The tree-sitter grammars Burin links keep their own licenses, listed in
[THIRD-PARTY-GRAMMARS.txt](THIRD-PARTY-GRAMMARS.txt).
