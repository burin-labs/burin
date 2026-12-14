//! Fast-linker detection and opt-in enablement.
//!
//! Link time is the dominant cost of the edit/build inner loop. The right lever
//! is platform-specific (as of 2025-2026):
//!
//! - **Linux:** rust-lld is already the default linker since Rust 1.90, so most
//!   of the win is free. `mold` is a further opt-in gain; we enable it by
//!   appending a marked stanza to the developer's GLOBAL cargo config.
//! - **macOS:** Apple's default linker (`ld_prime`, Xcode 15+) is already fast.
//!   `mold`'s Mach-O support was moved to a paid, effectively-abandoned fork, so
//!   there is nothing to install — [`detect`] returns `None` and `setup`
//!   instead points at the `split-debuginfo` dev-profile knob.
//! - **Windows/other hosts:** cargo/rustup's platform defaults are left alone.
//!   In particular, we never write Unix `-fuse-ld=...` flags into a Windows
//!   global Cargo config.
//!
//! We keep all of this OFF in the committed repo config so CI and contributors
//! without the linker still build. Global scope is deliberate: the stanza is
//! keyed to the host target and a drop-in linker, so it is safe for other Rust
//! projects and trivially reversible.

use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{bail, Context, Result};

use crate::workspace::capture;

/// Marker comment identifying the stanza this tool manages, so we can detect an
/// existing enablement and never write it twice.
pub const MANAGED_MARKER: &str =
    "# burin-tui-xtask: fast linker (managed) — remove this block to disable";

/// A fast linker found on the host, with the cargo rustflag that selects it.
pub struct FoundLinker {
    /// Display name, e.g. `mold` or `ld64.mold`.
    pub name: String,
    /// Absolute path to the linker binary.
    pub path: String,
    /// The `link-arg` value that selects it (`-fuse-ld=…`).
    pub link_arg: String,
}

/// The host target triple, parsed from `rustc -vV`.
pub fn host_triple() -> String {
    capture("rustc", &["-vV"])
        .and_then(|out| {
            out.lines()
                .find_map(|l| l.strip_prefix("host: ").map(|s| s.trim().to_string()))
        })
        .unwrap_or_else(|| "unknown".to_string())
}

/// Detect an available opt-in fast linker for the host.
///
/// macOS returns `None` on purpose: the default `ld_prime` is already fast and
/// `mold`/`lld` bring no worthwhile Mach-O gain. Linux prefers `mold`, then
/// `lld`, over the (already-decent) rust-lld default. Windows also returns
/// `None`: the `-fuse-ld=...` rustflag we manage here is a Unix compiler-driver
/// knob, not a portable MSVC linker setting.
pub fn detect() -> Option<FoundLinker> {
    detect_for_target_os(current_target_os(), which)
}

fn current_target_os() -> &'static str {
    if cfg!(target_os = "linux") {
        "linux"
    } else if cfg!(target_os = "macos") {
        "macos"
    } else if cfg!(target_os = "windows") {
        "windows"
    } else {
        "other"
    }
}

fn detect_for_target_os(
    target_os: &str,
    mut find_bin: impl FnMut(&str) -> Option<String>,
) -> Option<FoundLinker> {
    if target_os != "linux" {
        return None;
    }

    // On Linux modern gcc/clang understand `-fuse-ld=mold` by name; mirror the
    // value the CI fast-lane already uses.
    if let Some(path) = find_bin("mold") {
        return Some(FoundLinker {
            name: "mold".into(),
            path,
            link_arg: "-fuse-ld=mold".into(),
        });
    }
    if let Some(path) = find_bin("ld.lld").or_else(|| find_bin("lld")) {
        return Some(FoundLinker {
            name: "lld".into(),
            path,
            link_arg: "-fuse-ld=lld".into(),
        });
    }
    None
}

/// Resolve an executable to an absolute path via `which`.
fn which(bin: &str) -> Option<String> {
    capture("which", &[bin]).and_then(|out| {
        out.lines()
            .map(str::trim)
            .find(|line| !line.is_empty())
            .map(str::to_string)
    })
}

/// Path to the developer's global cargo config file.
pub fn global_config_path() -> Result<PathBuf> {
    let cargo_home = std::env::var_os("CARGO_HOME")
        .map(PathBuf::from)
        .or_else(|| home_dir().map(|h| h.join(".cargo")))
        .context("cannot locate CARGO_HOME or a home directory")?;
    Ok(cargo_home.join("config.toml"))
}

fn home_dir() -> Option<PathBuf> {
    std::env::var_os("HOME")
        .or_else(|| std::env::var_os("USERPROFILE"))
        .map(PathBuf::from)
}

/// The `[target.<triple>]` stanza that enables `linker`, with the managed marker.
pub fn config_stanza(linker: &FoundLinker) -> String {
    format!(
        "\n{marker}\n[target.{triple}]\nrustflags = [\"-C\", \"link-arg={link_arg}\"]\n",
        marker = MANAGED_MARKER,
        triple = host_triple(),
        link_arg = linker.link_arg,
    )
}

/// Whether the global cargo config already carries our managed stanza for this host.
pub fn is_enabled_globally(_linker: &FoundLinker) -> bool {
    let Ok(path) = global_config_path() else {
        return false;
    };
    is_enabled_at(&path)
}

/// Append the managed stanza to the global cargo config, backing up any
/// existing file first. Returns `(config_path, backup_path)`.
pub fn enable_globally(linker: &FoundLinker) -> Result<(PathBuf, Option<PathBuf>)> {
    let path = global_config_path()?;
    let backup = enable_at(&path, linker)?;
    Ok((path, backup))
}

/// Path-parameterized core of [`is_enabled_globally`], for testing.
fn is_enabled_at(path: &Path) -> bool {
    let target_key = format!("[target.{}]", host_triple());
    fs::read_to_string(path)
        .map(|c| c.contains(MANAGED_MARKER) && c.contains(&target_key))
        .unwrap_or(false)
}

/// Path-parameterized core of [`enable_globally`], for testing. Returns the
/// backup path when an existing config was preserved.
fn enable_at(path: &Path, linker: &FoundLinker) -> Result<Option<PathBuf>> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)
            .with_context(|| format!("creating cargo config dir {}", parent.display()))?;
    }
    let existing = fs::read_to_string(path).unwrap_or_default();

    // Never append a second `[target.<triple>]` table: cargo would reject the
    // duplicate key. If the user already configures this target (and it isn't
    // our own managed block), leave their config untouched and tell them.
    let target_key = format!("[target.{}]", host_triple());
    if existing.contains(&target_key) && !existing.contains(MANAGED_MARKER) {
        bail!(
            "{} already has a {target_key} section. Add `rustflags = [\"-C\", \"link-arg={}\"]` \
             to it by hand to enable the fast linker.",
            path.display(),
            linker.link_arg,
        );
    }

    let mut backup = None;
    if !existing.is_empty() {
        let bak = path.with_extension("toml.bak");
        fs::write(&bak, &existing).with_context(|| format!("writing backup {}", bak.display()))?;
        backup = Some(bak);
    }
    let updated = format!("{existing}{}", config_stanza(linker));
    fs::write(path, updated).with_context(|| format!("writing {}", path.display()))?;
    Ok(backup)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fake_linker() -> FoundLinker {
        FoundLinker {
            name: "mold".into(),
            path: "/usr/bin/mold".into(),
            link_arg: "-fuse-ld=mold".into(),
        }
    }

    fn scratch_dir(tag: &str) -> PathBuf {
        let dir =
            std::env::temp_dir().join(format!("burin-tui-xtask-{}-{}", std::process::id(), tag));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn stanza_carries_marker_target_and_link_arg() {
        let stanza = config_stanza(&fake_linker());
        assert!(stanza.contains(MANAGED_MARKER));
        assert!(stanza.contains(&format!("[target.{}]", host_triple())));
        assert!(stanza.contains("link-arg=-fuse-ld=mold"));
    }

    #[test]
    fn enable_is_detected_and_idempotent_by_marker() {
        let path = scratch_dir("enable").join("config.toml");
        assert!(!is_enabled_at(&path));

        let backup = enable_at(&path, &fake_linker()).unwrap();
        // Nothing existed, so nothing was backed up.
        assert!(backup.is_none());
        assert!(is_enabled_at(&path));
    }

    #[test]
    fn refuses_to_duplicate_an_existing_target_section() {
        let path = scratch_dir("dup").join("config.toml");
        // A pre-existing, unmanaged [target.<triple>] section.
        fs::write(
            &path,
            format!("[target.{}]\nlinker = \"clang\"\n", host_triple()),
        )
        .unwrap();

        let err = enable_at(&path, &fake_linker()).unwrap_err();
        assert!(err.to_string().contains("already has"));
        // The user's config is left exactly as it was.
        assert!(!is_enabled_at(&path));
        assert!(!fs::read_to_string(&path).unwrap().contains(MANAGED_MARKER));
    }

    #[test]
    fn enable_preserves_existing_config_via_backup() {
        let path = scratch_dir("preserve").join("config.toml");
        fs::write(&path, "[net]\nretry = 10\n").unwrap();

        let backup = enable_at(&path, &fake_linker()).unwrap();
        assert!(backup.is_some(), "existing config should be backed up");

        let merged = fs::read_to_string(&path).unwrap();
        // The prior content survives and the managed stanza is appended.
        assert!(merged.contains("retry = 10"));
        assert!(merged.contains(MANAGED_MARKER));
        assert_eq!(
            fs::read_to_string(backup.unwrap()).unwrap(),
            "[net]\nretry = 10\n"
        );
    }

    #[test]
    fn detect_is_linux_only() {
        for target_os in ["macos", "windows", "freebsd"] {
            let found = detect_for_target_os(target_os, |_| {
                Some("/usr/bin/should-not-be-used".to_string())
            });
            assert!(
                found.is_none(),
                "{target_os} must not receive Unix -fuse-ld cargo config"
            );
        }
    }

    #[test]
    fn detect_prefers_mold_on_linux() {
        let found = detect_for_target_os("linux", |bin| {
            (bin == "mold").then(|| "/usr/bin/mold".to_string())
        })
        .unwrap();

        assert_eq!(found.name, "mold");
        assert_eq!(found.link_arg, "-fuse-ld=mold");
    }

    #[test]
    fn detect_falls_back_to_lld_on_linux() {
        let found = detect_for_target_os("linux", |bin| {
            (bin == "ld.lld").then(|| "/usr/bin/ld.lld".to_string())
        })
        .unwrap();

        assert_eq!(found.name, "lld");
        assert_eq!(found.link_arg, "-fuse-ld=lld");
    }
}
