# Contribute to Burin

This page covers how to build the project, what a pull request has to look
like, and how contributions are licensed.

## Where the rules live

1. [AGENTS.md](AGENTS.md) is the engineering contract. It says who owns each
   behavior, which artifacts are authoritative, and what evidence a claim
   needs. `CLAUDE.md` is a symlink to it.
2. [docs/engineering-principles.md](docs/engineering-principles.md) explains the
   reasoning behind those rules.
3. Scoped guidance files sit next to the code they govern, such as
   [Sources/AGENTS.md](Sources/AGENTS.md) and
   [crates/burin-tui/AGENTS.md](crates/burin-tui/AGENTS.md). Read the one that
   covers the directory you are about to change.

## Build and test

Run `make setup` once. It installs the pinned Harn runtime and, if pnpm is
installed, the Node tools that lint the documentation. Then:

| Task | Command |
| --- | --- |
| Build the TUI and headless binaries | `make build` |
| Type-check the Rust workspace | `make check` |
| Run the Rust tests | `make test` |
| Lint and format the Rust workspace | `make lint`, `make fmt` |
| Regenerate the Swift side of `host-core-ffi` after changing it (macOS) | `make bindings` |
| Build and test the Swift package (macOS) | `make swift-build`, `make swift-test` |
| Run every Swift test before a merge, including those CI cannot run | `make swift-test-all` |
| Run the Harn pipeline regressions | `pnpm run test:harn` |
| Move to another Harn release | `scripts/update-harn.sh vX.Y.Z` |

The Rust and Swift commands run at most two builds or test runs at once on one
machine. A third waits and shows which ones are running. Set
`BURIN_BUILD_SLOTS=0` to build without waiting, or another number to change the
limit.

Pass focused arguments with `ARGS`, for example `make test ARGS='-p burin-tui-util'`.
Prerequisites are the Rust toolchain pinned in
`crates/burin-tui/rust-toolchain.toml` and, for the macOS IDE, Xcode with
Swift 6.2 or later. The `pnpm` commands also need pnpm and the Node version in
`.node-version`.

## Open a pull request

- Title it `[Area] Sentence case description`, with one area in square brackets:
  `TUI`, `IDE`, `Core`, `Harn`, `Build`, `CI`, `Docs`,
  `Extension`, or `LSP`. Example: `[TUI] Fix flaky release runner probe`.
- Say what changed, why, the one risk, and how you verified the claim.
- A user-visible TUI change adds one `changelog.d/<id>.<category>.md` fragment.
  See [changelog.d/README.md](changelog.d/README.md).
- Keep a change scoped to one concern. Run the checks for the surface you
  touched before you push.

## Licensing

Burin is dual-licensed under [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE),
at your option. Unless you state otherwise, any contribution you submit for
inclusion is dual-licensed the same way, without additional terms.
