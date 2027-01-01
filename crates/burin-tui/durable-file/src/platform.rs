//! Path-based private-file utilities.
//! Unix whole-file replacement effects belong to the pinned Directory owner.

use std::fs::{File, OpenOptions};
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

/// Open `path` itself, never what a link there leads to. The opening decides,
/// so a link put there a moment earlier is refused too.
pub fn open_own_file(options: &mut OpenOptions, path: &Path) -> io::Result<File> {
    let refused = || {
        io::Error::other(format!(
            "{} is a link, and Burin does not write its records through links",
            path.display()
        ))
    };
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC);
        options
            .open(path)
            .map_err(|error| match error.raw_os_error() {
                Some(libc::ELOOP) => refused(),
                _ => error,
            })
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        use windows_sys::Win32::Storage::FileSystem::FILE_FLAG_OPEN_REPARSE_POINT;
        options.custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
        let file = options.open(path)?;
        if file.metadata()?.file_type().is_symlink() {
            return Err(refused());
        }
        Ok(file)
    }
    #[cfg(not(any(unix, windows)))]
    {
        if std::fs::symlink_metadata(path).is_ok_and(|found| found.file_type().is_symlink()) {
            return Err(refused());
        }
        options.open(path)
    }
}

/// [`restrict_file_to_owner`] for an open file, whatever its name leads to now.
pub fn restrict_open_file_to_owner(file: &File) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = file.set_permissions(std::fs::Permissions::from_mode(OWNER_ONLY_FILE));
    }
    #[cfg(not(unix))]
    let _ = file;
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
