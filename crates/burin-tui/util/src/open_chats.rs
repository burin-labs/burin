//! Which saved chats are open, so that nothing deletes one under a window.
//!
//! A window holds a shared system lock on a small file of its chat for as long
//! as it shows it. Whoever deletes a chat takes the same lock alone for that
//! moment, and leaves the chat when it cannot. The system drops a lock with its
//! process, so a crash keeps no chat and no file has to be judged by its age.
//!
//! The protection never stops a chat from opening: where the file cannot be
//! made, for example in a read-only folder, the chat opens without it.

use std::fs::{self, File, TryLockError};
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::time::Duration;

use crate::burin_dir::ensure_project_burin_subdir;
use crate::private_state::open_private_lock;
use crate::sha256::sha256_hex;

const DIRECTORY: &str = "open-chats";

/// Deleting a chat takes the lock only for a moment, so opening one waits it out.
const ATTEMPTS: u32 = 40;
const PAUSE: Duration = Duration::from_millis(25);

/// The programs that show a chat. Each has its own lock, so that a refusal can
/// say where the chat is open.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OpenIn {
    Terminal,
    MacApp,
}

impl OpenIn {
    const ALL: [Self; 2] = [Self::Terminal, Self::MacApp];

    const fn suffix(self) -> &'static str {
        match self {
            Self::Terminal => "terminal",
            Self::MacApp => "mac",
        }
    }

    /// Why this chat cannot be deleted now.
    #[must_use]
    pub fn refusal(self) -> &'static str {
        crate::localization::translate(match self {
            Self::Terminal => {
                "This chat is open in a terminal window. Close it there or switch to another chat, then delete it."
            }
            Self::MacApp => {
                "This chat is open in the Mac app. Close it there or switch to another chat, then delete it."
            }
        })
    }
}

/// Held by a window while it shows a chat.
#[derive(Debug)]
pub struct OpenChat {
    path: PathBuf,
    lock: File,
}

impl OpenChat {
    /// Say that a window of `program` shows the chat. `None` when that cannot
    /// be recorded; the chat opens anyway.
    #[must_use]
    pub fn claim(project_root: &str, session_id: &str, program: OpenIn) -> Option<Self> {
        let path = lock_path(project_root, session_id, program)?;
        for attempt in 0..ATTEMPTS {
            if attempt > 0 {
                std::thread::sleep(PAUSE);
            }
            match lock_file(&path, File::try_lock_shared) {
                Ok(lock) => return Some(Self { path, lock }),
                Err(TryLockError::WouldBlock) => {}
                Err(TryLockError::Error(_)) => return None,
            }
        }
        None
    }
}

impl Drop for OpenChat {
    fn drop(&mut self) {
        // The last window takes the file with it.
        if self.lock.unlock().is_ok() && self.lock.try_lock().is_ok() {
            remove_locked(&self.lock, &self.path);
        }
    }
}

/// Held while chats are deleted, so that no window opens one meanwhile.
#[derive(Debug, Default)]
pub struct Deletion(Vec<(PathBuf, File)>);

impl Deletion {
    /// Take the chats alone. An error names a program that has one open.
    pub fn claim<'a>(
        project_root: &str,
        session_ids: impl IntoIterator<Item = &'a str>,
    ) -> Result<Self, OpenIn> {
        let mut held = Self::default();
        for session_id in session_ids {
            for program in OpenIn::ALL {
                // No window could record anything here either.
                let Some(path) = lock_path(project_root, session_id, program) else {
                    return Ok(held);
                };
                match lock_file(&path, File::try_lock) {
                    Ok(lock) => held.0.push((path, lock)),
                    Err(TryLockError::WouldBlock) => return Err(program),
                    // Another person's window may hold a file that is not ours.
                    Err(TryLockError::Error(error))
                        if error.kind() == ErrorKind::PermissionDenied
                            && fs::symlink_metadata(&path).is_ok() =>
                    {
                        return Err(program)
                    }
                    Err(TryLockError::Error(_)) => {}
                }
            }
        }
        Ok(held)
    }
}

impl Drop for Deletion {
    fn drop(&mut self) {
        for (path, lock) in &self.0 {
            remove_locked(lock, path);
        }
    }
}

/// Open the file at `path` and lock it. Whoever had the lock alone removes the
/// file, and a lock on a removed file guards nothing, so then it starts over.
fn lock_file(
    path: &Path,
    mut lock: impl FnMut(&File) -> Result<(), TryLockError>,
) -> Result<File, TryLockError> {
    for _ in 0..ATTEMPTS {
        let file = open_private_lock(path).map_err(TryLockError::Error)?;
        lock(&file)?;
        if is_at(&file, path) {
            return Ok(file);
        }
    }
    Err(TryLockError::WouldBlock)
}

/// Remove the file `lock` holds alone, and never one that took its place.
fn remove_locked(lock: &File, path: &Path) {
    if is_at(lock, path) {
        let _ = fs::remove_file(path);
    }
}

/// Whether `path` still names this open file.
#[cfg(unix)]
fn is_at(file: &File, path: &Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    match (file.metadata(), fs::symlink_metadata(path)) {
        (Ok(file), Ok(there)) => (file.dev(), file.ino()) == (there.dev(), there.ino()),
        _ => false,
    }
}

/// The standard library cannot compare the files here.
#[cfg(not(unix))]
fn is_at(_: &File, path: &Path) -> bool {
    path.exists()
}

/// Whether windows can protect their chats in this project at all. Where they
/// cannot, for example in a read-only folder, nothing may promise it.
#[must_use]
pub fn can_protect(project_root: &str) -> bool {
    OpenChat::claim(project_root, "", OpenIn::Terminal).is_some()
}

/// The id only as a digest: what remains after a crash must not say which chats
/// there were, and an imported id may not fit a file name.
fn lock_path(project_root: &str, session_id: &str, program: OpenIn) -> Option<PathBuf> {
    let directory = ensure_project_burin_subdir(project_root, Path::new(DIRECTORY)).ok()?;
    let id = sha256_hex(session_id.as_bytes());
    Some(directory.join(format!("{id}.{}", program.suffix())))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn project() -> (crate::test_dir::TestDir, String) {
        let dir = crate::test_dir::TestDir::new("open-chats");
        let root = dir.to_string_lossy().into_owned();
        (dir, root)
    }

    /// Each time the file is replaced between opening and locking it, as when a
    /// deletion ends just then and another window opens the chat.
    #[cfg(unix)]
    #[test]
    fn a_lock_on_a_removed_file_does_not_count() {
        let (_dir, root) = project();
        let path = lock_path(&root, "chat", OpenIn::Terminal).expect("path");
        let replace = || {
            fs::remove_file(&path).expect("remove");
            OpenChat::claim(&root, "chat", OpenIn::Terminal).expect("another window")
        };

        let mut another = None;
        let deletion = lock_file(&path, |file| {
            another.get_or_insert_with(replace);
            file.try_lock()
        });
        assert!(matches!(deletion, Err(TryLockError::WouldBlock)));

        let mut another = None;
        let window = lock_file(&path, |file| {
            another.get_or_insert_with(replace);
            file.try_lock_shared()
        });
        drop(another);
        let _window = window.expect("window");
        assert_eq!(
            Deletion::claim(&root, ["chat"]).unwrap_err(),
            OpenIn::Terminal
        );
    }

    #[cfg(unix)]
    #[test]
    fn closing_a_window_leaves_the_file_of_another() {
        let (_dir, root) = project();
        let first = OpenChat::claim(&root, "chat", OpenIn::Terminal).expect("window");
        fs::remove_file(&first.path).expect("remove");
        let second = OpenChat::claim(&root, "chat", OpenIn::Terminal).expect("another window");
        drop(first);
        assert!(second.path.exists());
        assert!(Deletion::claim(&root, ["chat"]).is_err());
    }

    fn files(root: &str) -> usize {
        fs::read_dir(Path::new(root).join(".burin").join(DIRECTORY)).map_or(0, Iterator::count)
    }

    #[test]
    fn an_open_chat_cannot_be_deleted_until_its_last_window_closes() {
        let (_dir, root) = project();
        let first = OpenChat::claim(&root, "chat", OpenIn::Terminal).expect("first window");
        let second = OpenChat::claim(&root, "chat", OpenIn::Terminal).expect("second window");
        assert!(can_protect(&root));
        assert_eq!(
            Deletion::claim(&root, ["chat"]).unwrap_err(),
            OpenIn::Terminal
        );
        assert!(Deletion::claim(&root, ["another"]).is_ok());
        drop(first);
        assert_eq!(
            Deletion::claim(&root, ["chat"]).unwrap_err(),
            OpenIn::Terminal
        );
        drop(second);
        assert!(Deletion::claim(&root, ["chat"]).is_ok());
        assert_eq!(files(&root), 0);
    }

    #[test]
    fn a_refusal_names_the_program_that_has_the_chat() {
        let (_dir, root) = project();
        let _open = OpenChat::claim(&root, "chat", OpenIn::MacApp).expect("window");
        // One open chat among several keeps the whole group.
        assert_eq!(
            Deletion::claim(&root, ["other", "chat"]).unwrap_err(),
            OpenIn::MacApp
        );
    }

    #[cfg(unix)]
    #[test]
    fn a_chat_opens_where_nothing_can_be_recorded() {
        let (_dir, root) = project();
        let (_elsewhere, other) = project();
        std::os::unix::fs::symlink(&other, Path::new(&root).join(".burin")).expect("link");
        assert!(OpenChat::claim(&root, "chat", OpenIn::Terminal).is_none());
        assert!(Deletion::claim(&root, ["chat"]).is_ok());
        assert!(!can_protect(&root));
        assert_eq!(fs::read_dir(&other).expect("other folder").count(), 0);
    }
}
