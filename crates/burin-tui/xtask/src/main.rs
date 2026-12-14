//! `xtask` — the developer toolbox for the Burin Rust/ratatui TUI workspace.
//!
//! Run it via the cargo aliases wired in `../.cargo/config.toml`:
//!
//! ```text
//! cargo xtask doctor     # read-only report of the dev environment
//! cargo xtask setup      # install tools + enable the fast linker
//! cargo xtask ci         # run the fast-lane CI checks locally
//! cargo xtask deny       # run the cargo-deny supply-chain gate
//! cargo xtask snap       # review/accept insta snapshots
//! cargo xtask gallery    # render accepted .snap scenes to the terminal
//! ```
//!
//! The toolbox is intentionally dependency-light (anyhow + clap only): every
//! command shells out to `cargo`/`rustc`/`git` or reads files, so the crate
//! stays in the fast-lane default member set and never pulls the harn build.

mod ci;
mod deny;
mod doctor;
mod gallery;
mod linker;
mod setup;
mod snap;
mod workspace;

use anyhow::Result;
use clap::{Parser, Subcommand};

#[derive(Parser)]
#[command(
    name = "xtask",
    about = "Developer toolbox for the Burin Rust/ratatui TUI",
    long_about = "One entry point for the TUI inner dev loop: environment setup, \
a local mirror of the fast-lane CI checks, insta snapshot review, and a scene \
gallery that renders accepted .snap buffers to the terminal."
)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Report the dev environment (toolchain, fast linker, helper tools). Read-only.
    Doctor,
    /// Install helper tools (cargo-insta, cargo-nextest, bacon) and enable a fast linker.
    Setup {
        /// Skip installing missing cargo helper tools.
        #[arg(long)]
        no_install: bool,
        /// Skip writing the fast-linker stanza into the global cargo config.
        #[arg(long)]
        no_linker: bool,
        /// Print the plan without installing anything or editing any config.
        #[arg(long)]
        dry_run: bool,
    },
    /// Run the fast-lane checks locally, exactly as CI does (fmt, clippy, test, deny).
    Ci {
        /// Rewrite formatting in place instead of only checking it.
        #[arg(long)]
        fix: bool,
    },
    /// Run the cargo-deny supply-chain gate (bans, licenses, sources, advisories).
    Deny,
    /// Review or accept pending insta snapshots (wraps `cargo insta`).
    Snap {
        /// Accept all pending snapshots instead of opening the interactive review.
        #[arg(long)]
        accept: bool,
    },
    /// Render accepted `.snap` scenes straight to the terminal.
    Gallery {
        /// Scene name (or a unique substring). Omit with nothing else to list.
        name: Option<String>,
        /// List every available scene instead of rendering one.
        #[arg(long)]
        list: bool,
        /// Render every scene, one after another.
        #[arg(long)]
        all: bool,
    },
}

fn main() -> Result<()> {
    let cli = Cli::parse();
    let root = workspace::root();
    match cli.command {
        Command::Doctor => doctor::run(&root),
        Command::Setup {
            no_install,
            no_linker,
            dry_run,
        } => setup::run(&root, no_install, no_linker, dry_run),
        Command::Ci { fix } => ci::run(&root, fix),
        Command::Deny => deny::run(&root, true),
        Command::Snap { accept } => snap::run(&root, accept),
        Command::Gallery { name, list, all } => gallery::run(&root, name, list, all),
    }
}
