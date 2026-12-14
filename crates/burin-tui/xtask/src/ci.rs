//! `xtask ci` — run the fast-lane CI checks locally.
//!
//! Mirrors the required `rust-tui-fast` + `rust-tui-supply-chain` jobs in
//! `.github/workflows/ci.yml` so a dev can reproduce a red check without
//! pushing: format, clippy with warnings denied, the default-member test suite,
//! and the cargo-deny supply-chain gate.

use std::path::Path;

use anyhow::Result;

use crate::workspace::{has_bin, run_streamed};

pub fn run(root: &Path, fix: bool) -> Result<()> {
    if fix {
        println!("==> cargo fmt --all (rewriting)");
        run_streamed(root, "cargo", &["fmt", "--all"])?;
    } else {
        println!("==> cargo fmt --all --check");
        run_streamed(root, "cargo", &["fmt", "--all", "--check"])?;
    }

    println!("\n==> cargo clippy --all-targets -- -D warnings");
    run_streamed(
        root,
        "cargo",
        &["clippy", "--all-targets", "--", "-D", "warnings"],
    )?;

    println!("\n==> cargo test");
    run_streamed(root, "cargo", &["test"])?;

    // Supply-chain gate. Advisories are non-fatal here (they mirror the
    // advisory-only CI step); the deterministic bans/licenses/sources checks
    // still fail the run. Skipped with a hint when cargo-deny is not installed
    // so `xtask ci` stays usable before `xtask setup`.
    if has_bin("cargo-deny") {
        println!("\n==> supply-chain gate (cargo-deny)");
        crate::deny::run(root, false)?;
    } else {
        println!("\n==> supply-chain gate (cargo-deny): skipped — not installed");
        println!("    install it with `cargo xtask setup` to run it here (CI always runs it).");
    }

    println!("\nAll fast-lane checks passed.");
    Ok(())
}
