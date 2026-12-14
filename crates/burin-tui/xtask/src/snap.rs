//! `xtask snap` — review or accept pending insta snapshots.
//!
//! Thin wrapper over `cargo insta` so the snapshot workflow is discoverable
//! from the toolbox. `cargo xtask snap` opens the interactive review;
//! `cargo xtask snap --accept` accepts everything (use after eyeballing a diff).

use std::path::Path;

use anyhow::{bail, Result};

use crate::workspace::{has_bin, run_streamed};

pub fn run(root: &Path, accept: bool) -> Result<()> {
    if !has_bin("cargo-insta") {
        bail!("cargo-insta is not installed. Run `cargo xtask setup` (or `cargo install cargo-insta`).");
    }
    let action = if accept { "--accept" } else { "--review" };
    println!("==> cargo insta test {action}");
    run_streamed(root, "cargo", &["insta", "test", action])
}
