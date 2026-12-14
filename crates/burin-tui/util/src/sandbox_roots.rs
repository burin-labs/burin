//! The one validator for a host path someone grants the agent as a root.
//!
//! Two documents name such roots: `sandbox.json` (`process.read_roots` and
//! `process.write_roots`, child processes only) and the permission policy's
//! `external_roots` (every gate: the workspace boundary, Harn's file builtins,
//! and confined children). They must refuse the same shapes, so the check
//! lives here, below both the engine that loads `sandbox.json` and the
//! permissions crate that owns the policy document.

use anyhow::{anyhow, Result};
use std::path::Path;

/// Longest root accepted, in bytes.
pub const MAX_SANDBOX_ROOT_LEN: usize = 256;

/// Refuse a root that is empty, padded, over-long, relative, or so broad that
/// granting it would be the same as turning the boundary off.
///
/// `label` names the field in the error, so a person can find the entry.
pub fn validate_sandbox_root(label: &str, root: &str) -> Result<()> {
    let trimmed = root.trim();
    if trimmed.is_empty()
        || trimmed.len() > MAX_SANDBOX_ROOT_LEN
        || trimmed.chars().any(char::is_control)
        || trimmed != root
    {
        return Err(anyhow!(
            "{label} entries must be non-empty plain text paths up to {MAX_SANDBOX_ROOT_LEN} characters"
        ));
    }
    if !looks_absolute(trimmed) {
        return Err(anyhow!("{label} entries must be absolute paths"));
    }
    if is_broad_host_root(trimmed) {
        return Err(anyhow!(
            "{label} entry `{trimmed}` is too broad; use a named preset or a narrower root"
        ));
    }
    Ok(())
}

/// [`validate_sandbox_root`] plus the two extra refusals a policy
/// `external_roots` entry needs.
///
/// The home directory itself is refused because it holds every credential
/// store the sandbox's read-deny defaults exist to hide; a person who means
/// one project under it can name that project.
///
/// Glob metacharacters are refused because the read-only rule Burin
/// generates for each root is a path glob (`<root>` and `<root>/*`). A root
/// containing `*`, `?`, `[` or `{` would make that rule match paths the root
/// does not contain, or miss paths it does, so the write refusal would no
/// longer cover exactly what the read grant opens.
pub fn validate_external_read_root(label: &str, root: &str, home: Option<&Path>) -> Result<()> {
    validate_sandbox_root(label, root)?;
    if root
        .chars()
        .any(|ch| matches!(ch, '*' | '?' | '[' | ']' | '{' | '}'))
    {
        return Err(anyhow!(
            "{label} entry `{root}` contains a glob character; name a plain directory"
        ));
    }
    if let Some(home) = home {
        let bare = root.trim_end_matches(['/', '\\']);
        let home_text = home.to_string_lossy();
        if bare == home_text.trim_end_matches(['/', '\\']) {
            return Err(anyhow!(
                "{label} entry `{root}` is your home directory, which is too broad; name a directory inside it"
            ));
        }
    }
    Ok(())
}

pub fn looks_absolute(path: &str) -> bool {
    path.starts_with('/') || looks_like_windows_absolute(path)
}

pub fn looks_like_windows_absolute(path: &str) -> bool {
    let bytes = path.as_bytes();
    bytes.len() >= 3
        && bytes[1] == b':'
        && (bytes[2] == b'\\' || bytes[2] == b'/')
        && bytes[0].is_ascii_alphabetic()
}

pub fn is_broad_host_root(path: &str) -> bool {
    let trimmed = path.trim_end_matches(['/', '\\']);
    matches!(
        trimmed,
        "" | "/"
            | "/Applications"
            | "/Library"
            | "/System"
            | "/Users"
            | "/Volumes"
            | "/bin"
            | "/etc"
            | "/home"
            | "/opt"
            | "/private"
            | "/private/etc"
            | "/private/tmp"
            | "/private/var"
            | "/private/var/tmp"
            | "/sbin"
            | "/tmp"
            | "/usr"
            | "/var"
            | "/var/tmp"
    ) || is_windows_drive_root(trimmed)
}

pub fn is_windows_drive_root(path: &str) -> bool {
    let bytes = path.as_bytes();
    bytes.len() == 2 && bytes[1] == b':' && bytes[0].is_ascii_alphabetic()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The refusals an external root adds on top of the sandbox-root checks,
    /// each paired with an accepted neighbour so a validator that refused
    /// everything could not pass.
    #[test]
    fn an_external_root_refuses_home_globs_and_broad_roots_and_accepts_a_project() {
        let home = Path::new("/Users/someone");
        let label = "external_roots";
        assert!(
            validate_external_read_root(label, "/Users/someone/projects/fixture", Some(home))
                .is_ok()
        );
        for refused in [
            "/Users/someone",
            "/Users/someone/",
            "/Users/someone/projects/*",
            "/Users/someone/projects/a[1]",
            "/",
            "/tmp",
            "/var/tmp",
            "/private/etc",
            "/private/var/tmp",
            "relative/path",
            " /Users/someone/projects/fixture",
        ] {
            assert!(
                validate_external_read_root(label, refused, Some(home)).is_err(),
                "{refused} must be refused"
            );
        }
    }
}
