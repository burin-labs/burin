//! `xtask doctor` — a read-only report of the TUI dev environment.
//!
//! Prints the toolchain, whether a fast linker is available/enabled, and which
//! optional helper tools are installed, with the exact command to fix each gap.
//! Never mutates anything; `xtask setup` does the fixing.

use std::path::Path;

use anyhow::Result;

use crate::linker;
use crate::workspace::{capture, has_bin};

pub fn run(_root: &Path) -> Result<()> {
    println!("burin-tui dev environment\n");

    let rustc = capture("rustc", &["--version"]).unwrap_or_else(|| "not found".into());
    let cargo = capture("cargo", &["--version"]).unwrap_or_else(|| "not found".into());
    println!("  toolchain");
    println!("    rustc            {rustc}");
    println!("    cargo            {cargo}");
    println!("    host triple      {}", linker::host_triple());

    println!("\n  fast linker (opt-in, ~2-5x faster relinks)");
    if cfg!(target_os = "macos") {
        // mold's Mach-O path is an abandoned paid fork; ld_prime is already fast.
        println!("    linker           Apple ld_prime (default) — already fast, no action needed");
        println!("    macOS lever      split-debuginfo (see DEVELOPMENT.md > Fast builds)");
    } else if cfg!(target_os = "windows") {
        println!("    linker           Rust/MSVC defaults — no action needed");
        println!("    status           automatic fast-linker setup is Linux-only");
    } else if !cfg!(target_os = "linux") {
        println!("    linker           platform default — no action needed");
        println!("    status           automatic fast-linker setup is Linux-only");
    } else {
        match linker::detect() {
            Some(found) => {
                println!("    linker           {} ({})", found.name, found.path);
                if linker::is_enabled_globally(&found) {
                    println!("    status           enabled in global cargo config");
                } else {
                    println!("    status           available but NOT enabled");
                    println!("    enable           cargo xtask setup");
                }
            }
            None => {
                println!("    linker           rust-lld (default since Rust 1.90); mold not found");
                println!("    faster           cargo xtask setup  (installs/enables mold)");
            }
        }
    }

    println!("\n  helper tools");
    report_tool("cargo-insta", has_bin("cargo-insta"), "snapshot review");
    report_tool(
        "cargo-nextest",
        has_bin("cargo-nextest"),
        "faster test runner",
    );
    report_tool("bacon", has_bin("bacon"), "background check/clippy/test");
    report_tool("cargo-deny", has_bin("cargo-deny"), "supply-chain gate");

    println!("\n  next steps");
    println!("    cargo xtask setup      install the above + enable the fast linker");
    println!("    cargo xtask ci         run the fast-lane checks locally");
    println!("    cargo xtask deny       run the cargo-deny supply-chain gate");
    println!("    cargo xtask gallery    browse rendered TUI scenes");
    Ok(())
}

fn report_tool(name: &str, present: bool, purpose: &str) {
    let mark = if present { "ok" } else { "--" };
    println!("    [{mark}] {name:<14} {purpose}");
}
