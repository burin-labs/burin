# Developing the Burin Rust/ratatui TUI

This is the velocity playbook for `crates/burin-tui/`. The workspace is split so
incremental rebuilds touch one crate, and a small dev toolbox (`cargo xtask`)
wraps the inner loop so nothing is a folk secret. If you are new here, run:

```sh
cargo xtask setup      # install a fast linker + helper tools (one time)
cargo xtask doctor     # verify the environment any time
```

## The dev toolbox: `cargo xtask`

`xtask` is a light, harn-free crate (`xtask/`) exposed through cargo aliases in
`.cargo/config.toml`. One entry point for the whole inner loop:

| Command | What it does |
| --- | --- |
| `cargo xtask doctor` | Read-only report: toolchain, fast-linker status, helper tools. |
| `cargo xtask setup` | Install `cargo-insta`/`cargo-nextest`/`bacon`/`cargo-deny` and enable a fast linker. |
| `cargo xtask ci` | Run the fast-lane checks locally (`fmt --check`, `clippy -D warnings`, `test`, `deny`). |
| `cargo xtask ci --fix` | Same, but rewrite formatting in place. |
| `cargo xtask deny` | Run the cargo-deny supply-chain gate (bans, licenses, sources, advisories). |
| `cargo xtask snap` | Review pending insta snapshots (`--accept` to accept all). |
| `cargo xtask gallery` | List rendered `.snap` scenes; `gallery <name>` renders one. |

Shorthand aliases exist for the common ones: `cargo doctor`, `cargo dev-setup`,
`cargo ci-local`, `cargo gallery`.

## Inner loop

- `cargo run -p burin-tui-app` — run the interactive TUI (`q`/`Esc` to quit).
- `bacon` — background `cargo check` on save; `bacon clippy` / `bacon test`.
- `cargo ci-local` — the exact gate CI runs, before you push. Mirrors the
  required `rust-tui-fast` + `rust-tui-supply-chain` jobs in
  `.github/workflows/ci.yml`.

Only the light default-member crates build on the fast path. `engine`, `app`,
and `headless` link the harn runtime (a git dependency, heavy + cross-repo
auth), so build them explicitly with `-p burin-tui-{engine,app,headless}`.

## Fast builds

Link time dominates the edit → build loop, and the right lever is
platform-specific (as of 2025–2026). `cargo xtask setup` applies the correct one:

- **Linux:** rust-lld is already the default linker since Rust 1.90, so most of
  the win is free. For a further gain, `setup` enables `mold` per-machine by
  appending a marked `[target.<host-triple>]` stanza to your **global**
  `~/.cargo/config.toml` (backing up any existing file first). It is
  intentionally **not** committed to the repo config so CI and contributors
  without mold still build. Undo by deleting the block marked
  `# burin-tui-xtask: fast linker (managed)`.
- **macOS:** Apple's default linker (`ld_prime`, Xcode 15+) is already fast —
  there is nothing to install. `mold`'s Mach-O support moved to a paid,
  abandoned fork, so don't chase it. The macOS lever is **split-debuginfo**:
  add `split-debuginfo = "unpacked"` under `[profile.dev]` to skip `dsymutil` on
  every build (big win). It is already the macOS default in recent cargo, but a
  docs-vs-behavior wrinkle makes it worth setting explicitly if you measure a
  regression.
- **Windows/other hosts:** `setup` leaves Cargo's linker configuration alone.
  The managed fast-linker stanza is Unix/Linux-specific (`-fuse-ld=...`), so the
  safe default is the Rust/MSVC platform toolchain.

`cargo xtask setup --dry-run` prints the exact plan (installs + config diff)
without changing anything. For even faster debug builds (needs a nightly
toolchain), the Cranelift codegen backend is a further experiment — see the
commented recipe in `.cargo/config.toml`. It is a 2025h2 project goal, not yet
"confidently recommendable", so treat it as a spike, not a default.

## Snapshot testing (insta + the gallery)

Render and widget code is snapshot-tested over `ratatui::TestBackend`. The
shared helper `burin_tui_util::test_backend::terminal(w, h)` builds a fixed-size
terminal; you draw into it and `insta::assert_snapshot!(terminal.backend())`.

Workflow when a snapshot changes:

```sh
cargo test                 # writes .snap.new for any diff
cargo xtask snap           # review each diff interactively (accept/reject)
cargo xtask snap --accept  # accept everything after eyeballing
```

Every accepted `.snap` is a scene you can eyeball without launching the app:

```sh
cargo gallery --list                       # every scene in the workspace
cargo gallery render/approval/approval_modal   # render one as a framed screenshot
```

The gallery reads the `.snap` files directly, so it has zero coupling to render
internals and grows automatically with every new snapshot test. When you add a
snapshot test, you add a gallery scene for free.

> **insta + nextest gotcha.** nextest runs each test in its own process, so a
> raw `cargo nextest run` + `cargo insta accept` only captures one test's
> pending snapshot. If you want nextest's speed for snapshot review, drive it
> *through* cargo-insta: `cargo insta test --test-runner nextest`. `cargo xtask
> snap` uses the default runner, which is always safe.

## End-to-end PTY tests (`burin-tui-testkit`)

Snapshots cover pure render functions; they cannot exercise raw-mode input, the
input thread, alternate-screen setup, or the real key → redraw loop. For that,
`burin-tui-testkit` spawns a binary in a real pseudo-terminal and drives it:

`burin-tui-testkit` re-exports Harn's `harn-terminal` leaf crate. Use
`TerminalSession` with typed `SessionOptions`/`InputEvent` values, capture the
rendered grid with `capture`, and fence input-driven waits with the capture's
revision and `wait_idle_after`. This keeps PTY lifecycle, VT parsing, key
encoding, and change-driven timing in one cross-platform implementation.
The interactive input thread forwards terminal resize events as repaint-only
inputs, so `resize` produces a fresh layout without mutating application state.

The crate's own smoke tests drive a POSIX shell on the fast path. The
Harn-owned `infra/tui-smoke.harn` pipeline drives the compiled `burin` binary
in the harn-linked CI job and reports typed screen captures.

That TUI smoke is also the deterministic prompt canary for the installed TUI:
it launches with pinned Harn, `HARN_LLM_PROVIDER=mock`, and
`BURIN_LLM_MOCK_PATH` pointing at `tui-smoke-reply.jsonl`, types a real
composer prompt, submits with Enter, and waits for `TUI_SMOKE_REPLY`. The
nightly IDE prompt-smoke work (issue 6080) therefore documents this existing
boundary instead of adding a second TUI harness; the macOS IDE's
large-workspace checkpoint/prompt smoke lives in `scripts/run-ui-smoke.sh`
because rewind checkpoints are BurinApp-owned.

## Faster test runs (`cargo nextest`)

`cargo nextest run` runs each test in its own process with better parallelism
and output than `cargo test`. The workspace profile lives in
`.config/nextest.toml` (slow-test guardrail; a `ci` profile with transient-flake
retries for a future nextest lane). CI still uses `cargo test`; nextest is a
dev-side accelerator.

## Supply-chain gate (`cargo deny`)

```sh
cargo xtask deny     # bans + licenses + sources + advisories, against deny.toml
```

The policy is `deny.toml`. It audits the **maximal** dependency graph
(`--all-features`, so a crate reachable only behind a feature flag is still
checked) for four things:

- **licenses** — an allow-list of permissive licenses (MIT/Apache/BSD/ISC/…
  plus `MPL-2.0`, which is present only via transitive Servo/imbl crates). A new
  dependency under any other license fails the gate, forcing a deliberate call.
  Every workspace crate is `publish = false` (declared once in the root
  `[workspace.package]`), so cargo-deny treats them as private application
  crates rather than as dependencies.
- **sources** — only crates.io and our own `github.com/burin-labs` git org
  (that is where the tag-pinned `harn` runtime comes from). Any other git/registry
  source is rejected as unreviewed.
- **bans** — duplicate-version and wildcard (`*`) requirement *warnings* (not
  hard failures — noise in a large transitive graph).
- **advisories** — RustSec vulnerabilities/yanked crates. A short, commented
  `ignore` list holds three transitive **unmaintained-only** crates
  (`yaml-rust`, `paste`, `bincode`) that have no safe upgrade; a real
  vulnerability is never ignored.

CI runs the same gate in `rust-tui-supply-chain` (required). There it splits the
run: `bans licenses sources` **blocks** the merge (deterministic — only changes
with `Cargo.lock`/`deny.toml`), while `advisories` is advisory-only, because the
RustSec database updates continuously and a brand-new advisory must never
deadlock an unrelated PR's auto-merge. `cargo xtask deny` fails on advisories
locally; `cargo xtask ci` treats them as non-fatal, matching CI.

## Deliberately not adopted (and why)

A 2025–2026 SOTA review looked at the rest of the ratatui DX landscape. These
were considered and left out on purpose:

- **`subsecond` hot-reload** — closed by measurement in #3323; do not wire into
  the documented loop. Release builds remain a no-op (`debug_assertions` off),
  so this was never a product feature — only a candidate for the inner loop.
  Upstream tip-crate-only (#4160) was fixed by DioxusLabs/dioxus#5291 (workspace
  hot-patching in `dioxus-cli`), and every high-churn `burin-tui-*` crate is
  already a **direct** dep of tip `app` (so the #5314 "indirect dep not watched"
  bug would not bite our layout). Git history since the Rust TUI scaffold
  (2026-05-29 → 2026-08-09) still shows tip `app` at only ~33% of line churn /
  ~21% of commit-touches (~37% of day-to-day product-crate lines); the rest is
  `util`/`headless`/`render`/`host`/…. Value therefore depends on workspace
  patching working end-to-end under a real driver. The available drivers are
  not ready for this binary: `dx serve --hotpatch` is Dioxus-oriented and needs
  a patch-receiver integration (ASLR/`main` address protocol) that ratatui +
  in-process Harn do not have; `cargo-hot` is explicitly "very broken"
  exploration and does not track the workspace-hotpatch work. Remaining
  subsecond limits (no struct-layout changes across a patch; experimental)
  still apply. bacon + the fast linker + gallery + PTY testkit cover the
  day-to-day need — reopen only if a non-Dioxus patch driver is production-ready
  *and* measured edit→see for library-crate edits beats that loop.
- **`cargo-hakari` (workspace-hack)** — its payoff is super-linear in workspace
  size and aimed at hundreds of third-party deps; at ~15 crates the churn isn't
  worth it. Revisit only if build-cache cost is *measured*.
- **`mold`/`wild` on macOS** — mold's Mach-O path is a paid, abandoned fork and
  wild is Linux-only. Use Apple's default `ld_prime` (see Fast builds).

## Crate map

`app` (entry/event loop) · `render` (drawing) · `state` (client stores) ·
`widgets` (reusable widgets) · `protocol` (typed ACP wrappers) · `input` ·
`engine` (in-process ACP client linking harn) · `commands` · `host` (ACP host
adapter) · `headless` (`burin headless`) · `util` (leaf helpers) ·
`permissions` · `testkit` (PTY harness) ·
`xtask` (this toolbox).

`util` and `permissions` are leaves (no other `burin-tui-*` dep). `xtask` and
`testkit` are light (no harn) and stay in the fast-lane default set, so CI
builds, clippies, and tests them.

## Changelog fragments

User-visible TUI changes need a fragment under repo-root `changelog.d/`, named
`<id>.<category>.md` (`category` = `added`/`changed`/`fixed`). The pre-commit
hook blocks a commit that adds more than 150 lines of `crates/burin-tui/**/*.rs`
without one. Quick path: `pnpm run tui:changelog -- "what changed"`. See
`changelog.d/README.md`.
