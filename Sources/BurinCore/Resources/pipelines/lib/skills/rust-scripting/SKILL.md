---
name: rust-scripting
short: Use Rust 2021/2024 syntax, Cargo conventions, Result-based errors, and ownership-aware edits for Rust projects.
description: Rust project guidance for Cargo packages, tests, ownership, lifetimes, and idiomatic error handling.
when-to-use: The repository contains Rust source, Cargo manifests, or Rust tests.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
---

# Rust Scripting

Prefer small, idiomatic Rust changes that preserve ownership boundaries.

- Cargo-style layout: library code in `src/lib.rs` + modules, binaries in `src/bin/` or `src/main.rs`, integration tests in `tests/`, unit tests in `#[cfg(test)] mod tests { ... }`.
- Keep public APIs explicit; avoid broad trait or lifetime abstractions unless existing code already needs them.
- Prefer `Result` propagation with `?`, precise error context, and no `unwrap()` in production paths unless the surrounding code already uses it intentionally.
- Tests use the built-in test harness: `#[test] fn name() { assert_eq!(a, b); }`. Async tests use `#[tokio::test]` or the workspace's runtime of choice — match the repo.
- Respect the `edition` declared in `Cargo.toml`. Do not add a new crate to `Cargo.toml` without a concrete need.
- Let `rustfmt` own formatting.

## Verification

- Use `cargo test` or the nearest scoped Cargo command when verifying.
- `cargo check` for fast type-checking, `cargo test -p <crate> <pattern>` for a focused run, `cargo test` for the workspace. Run `cargo clippy` when the project uses it.
