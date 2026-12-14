---
name: rust-cli
description: Rust command-line tool with clap for argument parsing and derive macros for ergonomic CLI definitions.
when-to-use: User wants to scaffold a Rust CLI tool using clap with derive macros.
user-invocable: true
disable-model-invocation: false
allowed-tools: [run, edit, look]
category: CLI
icon: terminal.fill
estimated-minutes: 2
tags: [rust, cli, clap]
suggested-open-file: src/main.rs
prerequisites:
  - name: Rust (via rustup)
    check-command: cargo --version
    version-regex: cargo (\d+\.\d+\.\d+)
    min-version: 1.75.0
    install-hint: "curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh"
    install-command: "curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y"
    docs-url: https://www.rust-lang.org/tools/install
    optional: false
version-check:
  package: clap
  registry: cargo
  last-known-version: 4.5.31
  last-updated: 2026-03-21
---

# Rust CLI project scaffolder

Scaffold a Rust CLI project using clap with derive macros. Use `cargo new` to create the project, then modify it to include:

- `Cargo.toml` with `clap` as a dependency (`features = ["derive"]`).
- `src/main.rs` with a `Cli` struct using the `clap::Parser` derive macro, including a sample `--name` argument and a `--verbose` flag.
- A `.gitignore` (cargo new generates this automatically).

The project should compile cleanly with `cargo build` and respond to `cargo run -- --help` after setup. Use `clap` v4.5+. Keep the initial example simple but demonstrate both positional args and flags.

## Agent notes

`cargo new` already creates `main.rs` and `Cargo.toml`. The agent should overwrite `src/main.rs` with the clap-based CLI code after the setup steps run. The first `cargo build` will download and compile all dependencies which can take 1-2 minutes. Rust edition 2021 is the default for new projects.

## Setup

Run `scripts/setup.sh "$PROJECT_NAME" "$PARENT_DIR"` to scaffold the project, then `scripts/post-setup.sh "$PROJECT_PATH"` for post-setup steps (optional).
