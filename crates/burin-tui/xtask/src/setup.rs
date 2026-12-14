//! `xtask setup` — bootstrap the TUI dev environment.
//!
//! Installs the optional helper tools that make the inner loop pleasant
//! (cargo-insta, cargo-nextest, bacon) and enables a fast linker where one
//! actually helps. Every mutation prints exactly what it did and how to undo it;
//! `--dry-run` prints the plan without touching anything.

use std::path::Path;

use anyhow::Result;

use crate::linker;
use crate::workspace::{has_bin, run_streamed};

/// Allow-list of exact crate names we install, keyed by the binary they provide.
/// A fixed list (never interpolated) is the defense against typosquatting.
const HELPER_TOOLS: &[(&str, &str)] = &[
    ("cargo-insta", "cargo-insta"),
    ("cargo-nextest", "cargo-nextest"),
    ("bacon", "bacon"),
    ("cargo-deny", "cargo-deny"),
];

pub fn run(root: &Path, no_install: bool, no_linker: bool, dry_run: bool) -> Result<()> {
    if dry_run {
        println!("Dry run — showing the plan, changing nothing.\n");
    } else {
        println!("Setting up the burin-tui dev environment.\n");
    }

    if no_install {
        println!("helper tools: skipped (--no-install)");
    } else {
        install_helper_tools(root, dry_run)?;
    }

    if no_linker {
        println!("\nfast linker: skipped (--no-linker)");
    } else {
        setup_linker(dry_run)?;
    }

    if dry_run {
        println!("\nDry run complete. Re-run without --dry-run to apply.");
    } else {
        println!("\nDone. Run `cargo xtask doctor` any time to re-check the environment.");
    }
    Ok(())
}

fn install_helper_tools(root: &Path, dry_run: bool) -> Result<()> {
    println!("helper tools:");
    for (bin, crate_name) in HELPER_TOOLS {
        if has_bin(bin) {
            println!("  [ok] {bin} already installed");
            continue;
        }
        if dry_run {
            println!("  would install {crate_name} (cargo install --locked {crate_name})");
            continue;
        }
        println!("  installing {crate_name} …");
        // `--locked` keeps the install reproducible against the crate's lockfile.
        run_streamed(root, "cargo", &["install", crate_name, "--locked"])?;
    }
    Ok(())
}

fn setup_linker(dry_run: bool) -> Result<()> {
    println!("\nfast linker:");

    if cfg!(target_os = "macos") {
        // Apple's default linker (ld_prime) is already fast; mold's Mach-O path
        // is a paid, abandoned fork. There is nothing to install here.
        println!("  macOS default linker (ld_prime) is already fast — no change needed.");
        println!("  For faster debug builds, the macOS lever is split-debuginfo;");
        println!("  see DEVELOPMENT.md > Fast builds.");
        return Ok(());
    }
    if cfg!(target_os = "windows") {
        println!("  Windows uses the Rust/MSVC linker defaults — no Cargo config change needed.");
        println!("  `xtask setup` only manages Unix -fuse-ld fast-linker flags on Linux.");
        return Ok(());
    }
    if !cfg!(target_os = "linux") {
        println!("  automatic fast-linker setup is Linux-only — no Cargo config change needed.");
        return Ok(());
    }

    let found = match linker::detect() {
        Some(found) => found,
        None => {
            print_linux_install_hint();
            return Ok(());
        }
    };

    println!("  found {} at {}", found.name, found.path);
    if linker::is_enabled_globally(&found) {
        println!("  already enabled in the global cargo config — nothing to do.");
        return Ok(());
    }

    if dry_run {
        println!(
            "  would append this to {}:",
            linker::global_config_path()?.display()
        );
        for line in linker::config_stanza(&found)
            .lines()
            .filter(|l| !l.is_empty())
        {
            println!("    {line}");
        }
        return Ok(());
    }

    let (config, backup) = linker::enable_globally(&found)?;
    println!(
        "  enabled by appending a marked stanza to {}",
        config.display()
    );
    if let Some(backup) = backup {
        println!("  (previous config backed up to {})", backup.display());
    }
    println!(
        "  undo: delete the block marked `{}`",
        linker::MANAGED_MARKER
    );
    Ok(())
}

/// Print how to get a fast linker on Linux. We never invoke a privileged package
/// manager on the developer's behalf.
fn print_linux_install_hint() {
    println!("  no extra fast linker found. rust-lld is already the default since Rust 1.90;");
    println!("  for a further gain, install mold and re-run `cargo xtask setup`:");
    println!("    sudo apt-get install -y mold      # Debian/Ubuntu");
    println!("    # or your distro's mold package");
}
