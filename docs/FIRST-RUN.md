# Burin TUI — first run

The shortest path from nothing to running the Burin coding agent (`burin`) in
one of your own repositories, written for someone who has never used Burin. The
last section lists the rough edges you will meet on the way.

This guide covers the terminal UI on macOS, Linux, and Windows, built from
source. The macOS desktop app builds from the same clone; see the
[README](../README.md#macos-ide).

## 1. Build it

There are no prebuilt downloads. You need Git, Node.js at the version in
`.node-version`, and [rustup](https://rustup.rs), which installs the pinned Rust
toolchain on the first build:

```sh
git clone https://github.com/burin-labs/burin.git
cd burin
./scripts/fetch-harn.sh
make build ARGS=--release
export PATH="$PWD/crates/burin-tui/target/release:$PATH"
burin --version
```

Keep the clone where you built it. `burin` reads its pipelines and provider
catalog from the checkout, so copying only the binary leaves them behind.

## 2. Set up a model provider

Starting `burin` without a saved or explicit model choice uses a supported
installed local model. If none is available, Burin opens a separate sample
workspace for a labelled offline example using recorded responses and real
file tools. You can complete that example without a provider key or model
download; it does not answer arbitrary prompts or modify your original project.

For live work, `/model` shows the available routes and resolved model. Headless
runs use the catalog's automatic default and consult installed inventory when
that default is local. A cloud route needs its provider key. Each session stops
at a $1.00 cost cap until you raise it.

**Cloud (optional).** For example, create a Fireworks account, generate an
API key, then make it available to Burin in any one of these ways:

```sh
# a) export it for the session, then launch
export FIREWORKS_API_KEY=fw_...
burin

# b) or persist it for your user (loaded on every launch)
mkdir -p ~/.burin && printf 'FIREWORKS_API_KEY=fw_...\n' >> ~/.burin/.env

# c) or per-project: put it in <your-repo>/.env
```

You can also enter the key from inside the TUI without leaving it: run `/keys set fireworks`
and paste it at the masked prompt. To use another cloud provider, such as
OpenRouter (`OPENROUTER_API_KEY`), configure its key the same way and pick one of
its routes with `/model`.

To route through **Vercel AI Gateway** instead, set `AI_GATEWAY_API_KEY` (the
legacy `VERCEL_AI_GATEWAY_API_KEY` alias also works), then select one of the
catalog's `vercel/...` model routes with `/model`. Burin forwards the catalog's
provider-qualified model ID, so the gateway—not Burin—owns the upstream route.

**Local (no cloud key, heavier setup).** Install [Ollama](https://ollama.com), pull the
local default model, and select it:

```sh
ollama pull gemma4:31b-nvfp4     # large download; needs a capable GPU/CPU
# then inside burin:
/model local
```

On first launch with no key configured, Burin opens a **Setup Walkthrough** that
shows the resolved provider, the default model, and exactly which environment
variable is missing — follow it if you get stuck.

## 3. Run your first task

```sh
cd /path/to/an/existing/git/repo
burin
```

Then:

1. Type a concrete request at the composer, e.g. `add a --version flag to the CLI and a test for it`, and press Enter.
2. Watch the agent read files and propose edits. When it wants to run a command or write a file, an **approval** prompt appears — press `y` to allow once, `a` to always allow that kind, or `n` to deny.
3. Review changes with `/review` (per-file and per-hunk accept/discard), and check spend any time in the top-right HUD or with `/cost`.
4. Useful keys: `Ctrl+R` search prior prompts, `Up/Down` recall them, `Ctrl+F` search the transcript, `Shift+Tab` cycle mode (agent → plan → ask → architect), `/help` for everything, `Ctrl+C` to quit.

Start in a repo with a clean git status so you can `git diff` / `git checkout` to
inspect or undo what the agent did.

If Burin saved your message but stopped before answering, reopen the chat and
type `/retry` when it appears. Burin uses the saved text and attachments once.

## Rough edges

- **Large binary.** The release profile strips by default. On Linux x86_64 the
  packaged binary is ~153 MB (≈53 MB gzip-9) after the lean Harn embed and
  curated grammar cutover (was ~219 MB unstripped / ~66 MB gzip-9). Remaining
  size is mostly the in-process Harn runtime and the curated language-grammar
  set.
- **Updates come from Git.** Pull the clone and build again to update.
- **Offline example scope.** Recorded responses cover one sample task. A live
  local assistant needs a supported installed model and capable hardware; a
  cloud assistant needs provider credentials.
- **Keep the checkout.** The binary reads its bundled pipelines, provider
  catalog, and Harn package from the clone it was built in.
