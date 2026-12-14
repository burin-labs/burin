//! Path-based private-file utilities.
//! Unix whole-file replacement effects belong to the pinned Directory owner.

use std::fs::OpenOptions;
#[cfg(not(any(unix, windows)))]
use std::io;
use std::path::Path;

/// Owner-only file mode (`rw-------`).
pub const OWNER_ONLY_FILE: u32 = 0o600;

/// Owner-only directory mode (`rwx------`).
pub const OWNER_ONLY_DIR: u32 = 0o700;

/// Apply the owner-only creation mode to `options`.
///
/// Affects the open only when it creates the file; an existing file is repaired
/// by [`restrict_file_to_owner`] instead.
pub fn with_private_mode(options: &mut OpenOptions) -> &mut OpenOptions {
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(OWNER_ONLY_FILE);
    }
    options
}

/// Restrict an existing file to its owner.
///
/// Best-effort by design: the caller has already written the file it was asked
/// to write, and a filesystem that cannot express unix modes — a mounted share,
/// a foreign filesystem — must not turn a successful session into a failed one.
pub fn restrict_file_to_owner(path: &Path) {
    set_mode(path, OWNER_ONLY_FILE);
}

/// Restrict an existing directory to its owner. Best-effort, as above.
pub fn restrict_directory_to_owner(path: &Path) {
    set_mode(path, OWNER_ONLY_DIR);
}

fn set_mode(path: &Path, mode: u32) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode));
    }
    #[cfg(not(unix))]
    {
        let _ = (path, mode);
    }
}

/// Move `source` onto `destination`, replacing it.
#[cfg(not(any(unix, windows)))]
pub fn replace_file(source: &Path, destination: &Path) -> io::Result<()> {
    std::fs::rename(source, destination)
}
