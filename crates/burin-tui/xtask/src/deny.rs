//! `xtask deny` — run the cargo-deny supply-chain gate locally.
//!
//! Mirrors the required `Rust TUI supply chain (cargo-deny)` CI job: it audits
//! the maximal dependency graph (`--all-features`) against `deny.toml` for
//! banned/duplicate crates, disallowed licenses, unreviewed sources, and known
//! security advisories.
//!
//! CI splits the run in two: the deterministic `bans licenses sources` checks
//! block a merge (they only change when `Cargo.lock` does), while `advisories`
//! is advisory-only there because the RustSec database updates continuously and
//! a brand-new advisory must not block an unrelated PR. Locally we surface both
//! so a developer sees the whole picture; `advisories_fatal` controls whether a
//! fresh advisory fails the command (`xtask deny` = yes, `xtask ci` = no).

use std::path::Path;

use anyhow::{bail, Result};

use crate::workspace::{has_bin, run_streamed};

/// Run the deterministic supply-chain gate (bans + licenses + sources), then the
/// security-advisory scan. Returns `Ok(())` when the deterministic gate passes;
/// an advisory failure only propagates when `advisories_fatal` is set.
///
/// Bails with an install hint if cargo-deny is not on `PATH`.
pub fn run(root: &Path, advisories_fatal: bool) -> Result<()> {
    if !has_bin("cargo-deny") {
        bail!(
            "cargo-deny is not installed.\n  \
             install it with `cargo xtask setup` (or `cargo install cargo-deny --locked`),\n  \
             then re-run `cargo xtask deny`."
        );
    }

    println!("==> cargo deny --all-features check bans licenses sources");
    run_streamed(
        root,
        "cargo",
        &[
            "deny",
            "--all-features",
            "check",
            "bans",
            "licenses",
            "sources",
        ],
    )?;

    println!("\n==> cargo deny --all-features check advisories");
    let advisories = run_streamed(
        root,
        "cargo",
        &["deny", "--all-features", "check", "advisories"],
    );
    match advisories {
        Ok(()) => println!("\nSupply-chain gate passed."),
        Err(err) if advisories_fatal => return Err(err),
        Err(_) => {
            // Non-fatal: the deterministic gate is green; only a security
            // advisory (or a newly-unmaintained crate) tripped. Surface it
            // loudly but let the caller continue, matching CI.
            println!(
                "\nNote: `cargo deny check advisories` reported findings above. \
                 These do not fail `xtask ci` (the RustSec database updates \
                 continuously); review them and, if needed, fix the dependency \
                 or add a justified ignore to deny.toml."
            );
        }
    }
    Ok(())
}
