//! Locating the burin-tui workspace root and running child processes against it.

use std::path::{Path, PathBuf};
use std::process::Command;

use anyhow::{bail, Context, Result};

/// The burin-tui workspace root, resolved at compile time.
///
/// `xtask`'s manifest lives at `<workspace>/xtask/Cargo.toml`, so the workspace
/// root is its parent. Resolving from `CARGO_MANIFEST_DIR` makes every command
/// independent of the caller's current directory.
pub fn root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .expect("xtask manifest dir always has a parent (the workspace root)")
        .to_path_buf()
}

/// Run a command in `dir`, streaming its stdout/stderr, and fail loudly on a
/// non-zero exit. Used by the `ci`/`snap`/`setup` steps that mirror CI.
pub fn run_streamed(dir: &Path, program: &str, args: &[&str]) -> Result<()> {
    let pretty = format!("{program} {}", args.join(" "));
    let status = Command::new(program)
        .args(args)
        .current_dir(dir)
        .status()
        .with_context(|| format!("failed to spawn `{pretty}`"))?;
    if !status.success() {
        bail!("`{pretty}` failed with {status}");
    }
    Ok(())
}

/// Capture a command's trimmed stdout, or `None` if it cannot be spawned or
/// exits non-zero. Used for read-only probes in `doctor`/`setup`.
pub fn capture(program: &str, args: &[&str]) -> Option<String> {
    let output = Command::new(program).args(args).output().ok()?;
    if !output.status.success() {
        return None;
    }
    Some(String::from_utf8_lossy(&output.stdout).trim().to_string())
}

/// Whether an executable is resolvable on `PATH`.
pub fn has_bin(program: &str) -> bool {
    // `--version` is understood by every tool we probe; a spawn failure means
    // the binary is absent, which is exactly what we want to detect.
    Command::new(program)
        .arg("--version")
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}
