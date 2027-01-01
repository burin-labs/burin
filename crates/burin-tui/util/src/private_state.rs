//! ONE owner for the invariant "this is private project state".
//!
//! Burin writes a session's whole working record into project-local `.burin/`:
//! conversation snapshots, the event transcript, dogfooding feedback, prompt
//! history, usage rollups, environment diagnosis. In a coding agent those hold
//! strictly more than the prompts a user typed — they hold the assistant's
//! replies, every tool call, and every tool *output*, which is to say file
//! contents and command output from the user's machine.
//!
//! Created with the default umask that lands at `0755`/`0644`: readable by any
//! other local account. On a single-user laptop that is academic. On a shared
//! build box, a CI host, or any machine with a second human or service account,
//! it means `cat` is sufficient to read every prompt, transcript, and tool
//! output of every Burin project on the host.
//!
//! # Why this module exists rather than a `chmod` at each writer
//!
//! Permissions are a per-write-site obligation that every future writer has to
//! remember, which is exactly the shape that decays. #5719 hardened
//! `input-history.ndjson` with a private file-local helper and its siblings
//! stayed exposed, so the fix read as complete and was not.
//!
//! Two controls, in order of durability:
//!
//! 1. **Directory mode is the load-bearing one.** [`restrict_dir_to_owner`] is
//!    applied by `burin_dir` to `.burin/` and every subdirectory it creates, so
//!    a writer that never heard of this module still lands inside a `0700`
//!    directory. This is the only control that does not depend on future code
//!    remembering anything.
//! 2. **File mode is defense in depth.** The open helpers here create
//!    session-state files `0600` *at creation*, so there is no window in which
//!    the file exists world-readable, and repair an existing file in place so
//!    installs created by an earlier build get fixed rather than staying
//!    exposed for the life of the project.
//!
//! # What lives here, and what does not
//!
//! This module owns the *policy*: which of Burin's documents count as private
//! project state. The mechanics — owner-only creation modes, staging files,
//! flushing, replacement — belong to `burin-tui-durable-file`, which every
//! writer in the workspace shares. The two stayed together for as long as this
//! was the only module that cared; it is not any more.
//!
//! # Platform
//!
//! Unix-gated. On Windows every function here is a no-op that returns the file
//! unchanged: NTFS ACLs are inherited from the parent directory and there is no
//! umask analogue to correct, so there is nothing to express and nothing to
//! fail. Callers get the same API on every platform and never branch.

use std::io;
use std::path::Path;

pub use burin_tui_durable_file::{
    create_new_private, open_private_append, open_private_append_in_home, open_private_lock, read,
    read_to_string, restrict_directory_to_owner as restrict_dir_to_owner, restrict_file_to_owner,
    OWNER_ONLY_DIR as OWNER_ONLY_DIR_MODE, OWNER_ONLY_FILE as OWNER_ONLY_FILE_MODE,
};

/// Replace a private project-state file's contents, keeping it owner-only.
///
/// A crash leaves either the old complete document or the new complete one; it
/// never leaves a truncated transcript, credential, or prompt history behind.
pub fn write_private_atomic(path: &Path, bytes: &[u8]) -> io::Result<()> {
    burin_tui_durable_file::replace_private(path, bytes).map_err(io::Error::from)
}

/// Create `path`'s parent chain as owner-only directories.
pub fn create_private_dir_all(path: &Path) -> io::Result<()> {
    burin_tui_durable_file::create_private_dir_all(path)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn mode_of(path: &Path) -> u32 {
        std::fs::metadata(path)
            .expect("metadata")
            .permissions()
            .mode()
            & 0o777
    }

    /// The policy assertion this module owns: a private write lands owner-only.
    /// The mechanics behind it — staging, flushing, replacement, concurrency —
    /// are proven in `burin-tui-durable-file`, not restated here.
    #[test]
    fn a_private_write_is_owner_only_and_complete() {
        let temp = tempfile::tempdir().expect("tempdir");
        let path = temp.path().join("credentials.json");
        write_private_atomic(&path, b"{\"one\":1}\n").expect("first write");
        write_private_atomic(&path, b"{\"two\":2}\n").expect("replace");

        assert_eq!(std::fs::read(&path).expect("read"), b"{\"two\":2}\n");
        assert_eq!(mode_of(&path), OWNER_ONLY_FILE_MODE);
    }

    #[test]
    fn an_appended_file_is_owner_only() {
        let temp = tempfile::tempdir().expect("tempdir");
        let path = temp.path().join("state.ndjson");
        drop(open_private_append(&path).expect("open"));
        assert_eq!(mode_of(&path), OWNER_ONLY_FILE_MODE);
    }

    #[test]
    fn restrict_dir_is_owner_only() {
        let temp = tempfile::tempdir().expect("tempdir");
        let dir = temp.path().join("conversations");
        std::fs::create_dir(&dir).expect("mkdir");
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o755)).expect("loosen");
        restrict_dir_to_owner(&dir);
        assert_eq!(mode_of(&dir), OWNER_ONLY_DIR_MODE);
    }

    /// A missing path must not panic or propagate: these helpers are
    /// best-effort and run on paths a concurrent process may have removed.
    #[test]
    fn restricting_a_missing_path_is_silent() {
        let temp = tempfile::tempdir().expect("tempdir");
        restrict_dir_to_owner(&temp.path().join("gone"));
        restrict_file_to_owner(&temp.path().join("gone.json"));
    }
}
