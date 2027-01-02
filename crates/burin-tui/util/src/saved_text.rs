//! Text that Burin copied out of a project's files and keeps for later prompts:
//! descriptions of files and folders, the scan, and the overview.
//!
//! What may be copied depends on the path rules. Text that was saved in an older
//! format, or under other rules, is thrown away and built again when needed.

use std::fs::{self, File};
use std::io;
use std::path::Path;

use crate::paths::burin_home;
use crate::private_state::open_private_lock;
use crate::sha256::sha256_hex;
use crate::workspace_trust::allows_project_programs;

/// Raise this when a change decides differently what may be saved.
const FORMAT: &str = "3";

/// Beside the saved text, so a deleted state folder starts afresh.
const STAMP: &str = "saved-text-rules";

/// Lessons from earlier sessions. Nothing can build these again.
const KEPT: [&str; 2] = ["learned_gotcha_cards", "structured_gotcha_cards_v1"];

/// Throws saved text away that doesn't belong to this format and these rules.
/// Every start of a Harn engine or process passes here.
pub(crate) fn discard_outdated(project_root: &Path, state_dir: &Path) {
    let stamp = state_dir.join(STAMP);
    let outdated = || {
        let current = format!("{FORMAT} {}", rules_digest(project_root));
        let kept = fs::read_to_string(&stamp).is_ok_and(|saved| saved == current);
        (!kept).then_some(current)
    };
    if outdated().is_none() {
        return;
    }
    // Programs that start together take turns, and the second finds the work
    // done: the first may have saved new text by then. Where no lock can be
    // taken, outdated text still goes.
    let turn = take_turn(state_dir);
    if let Some(current) = outdated() {
        // A failure leaves no stamp, so the next start tries again.
        if discard(project_root, state_dir).is_ok() && state_dir.is_dir() {
            let _ = burin_tui_durable_file::replace(&stamp, current.as_bytes());
        }
    }
    if let Some(turn) = turn {
        // Closing it is not enough while a program started meanwhile shares it.
        let _ = turn.unlock();
    }
}

fn take_turn(state_dir: &Path) -> Option<File> {
    if state_dir.is_symlink() {
        return None;
    }
    let lock = open_private_lock(&state_dir.join(format!("{STAMP}.lock"))).ok()?;
    lock.lock().ok()?;
    Some(lock)
}

fn discard(project_root: &Path, state_dir: &Path) -> io::Result<()> {
    // A link could make this reach into another folder.
    let index = project_root.join(".burin/index");
    let overview = project_root.join(".burin/architecture");
    let digests = project_root.join(".burin/context-digests");
    let burin = project_root.join(".burin");
    if [state_dir, &burin].iter().any(|folder| folder.is_symlink()) {
        return Err(io::Error::other("the folder of the saved text is a link"));
    }
    let metadata = state_dir.join("metadata");
    for entry in entries(&metadata)? {
        if !KEPT.iter().any(|name| entry.file_name() == *name) {
            remove(&entry.path())?;
        }
    }
    remove(&state_dir.join("directory-metadata.json"))?;
    for (folder, name) in [
        (&index, "scan-result.json"),
        (&index, "repo-map.txt"),
        (&overview, "atlas.json"),
        (&overview, "atlas.stamp.json"),
    ] {
        if !folder.is_symlink() {
            remove(&folder.join(name))?;
        }
    }
    for entry in entries(&digests)? {
        let path = entry.path();
        // The person's own review decisions stay.
        if path.extension().is_some_and(|kind| kind == "md") || path.ends_with("manifest.json") {
            remove(&path)?;
        }
    }
    Ok(())
}

/// The folder's entries. A folder that is missing has none. A link is removed
/// instead of followed.
fn entries(folder: &Path) -> io::Result<Vec<fs::DirEntry>> {
    if folder.is_symlink() {
        remove(folder)?;
    }
    match fs::read_dir(folder) {
        Ok(entries) => entries.collect(),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(error) => Err(error),
    }
}

/// Removes a file, a folder or a link itself. What is already gone is fine.
fn remove(path: &Path) -> io::Result<()> {
    let result = match fs::symlink_metadata(path) {
        Ok(found) if found.is_dir() => fs::remove_dir_all(path),
        Ok(_) => fs::remove_file(path),
        Err(error) => Err(error),
    };
    match result {
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        other => other,
    }
}

/// The person's rules, and the project's own once the folder is trusted.
fn rules_digest(project_root: &Path) -> String {
    let own = burin_home()
        .and_then(|home| fs::read(home.join("permission-policy.json")).ok())
        .unwrap_or_default();
    let project = fs::read(project_root.join(".burin/permission-policy.json"))
        .ok()
        .filter(|_| allows_project_programs(project_root))
        .unwrap_or_default();
    sha256_hex(format!("{} {}", sha256_hex(&own), sha256_hex(&project)).as_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_env::EnvGuard;

    fn write(path: &Path, text: &str) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, text).unwrap();
    }

    #[test]
    fn saved_text_lasts_as_long_as_the_format_and_the_rules() {
        let (home, project) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let environment = EnvGuard::new(&["BURIN_HOME"]);
        environment.set("BURIN_HOME", home.path());
        let (root, state) = (project.path(), project.path().join(".harn"));
        let saved = [
            state.join("metadata/facts/entries.json"),
            state.join("metadata/burin_3Apath_blurb/entries.json"),
            root.join(".burin/index/scan-result.json"),
            root.join(".burin/architecture/atlas.json"),
            root.join(".burin/architecture/atlas.stamp.json"),
            root.join(".burin/context-digests/src.md"),
        ];
        let kept = [
            state.join("metadata/learned_gotcha_cards/entries.json"),
            root.join(".burin/context-digests/review-state.json"),
        ];
        let save = || {
            saved
                .iter()
                .chain(&kept)
                .for_each(|path| write(path, "text"))
        };
        let present = || saved.iter().filter(|path| path.exists()).count();

        // Text from before this format has no stamp.
        save();
        discard_outdated(root, &state);
        assert_eq!(present(), 0);

        save();
        discard_outdated(root, &state);
        assert_eq!(present(), saved.len(), "unchanged rules keep it");

        write(
            &home.path().join("permission-policy.json"),
            "{\"rules\": []}",
        );
        discard_outdated(root, &state);
        assert_eq!(present(), 0, "changed rules don't");
        assert!(kept.iter().all(|path| path.exists()));
    }

    #[test]
    fn a_program_that_waited_keeps_what_the_first_one_saved() {
        let (home, project) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let environment = EnvGuard::new(&["BURIN_HOME"]);
        environment.set("BURIN_HOME", home.path());
        let (root, state) = (project.path(), project.path().join(".harn"));
        let text = state.join("metadata/facts/entries.json");
        write(&text, "old");

        let first = take_turn(&state).unwrap();
        std::thread::scope(|scope| {
            let second = scope.spawn(|| discard_outdated(root, &state));
            std::thread::sleep(std::time::Duration::from_millis(200));
            assert!(!second.is_finished(), "the second start waits");
            let stamp = format!("{FORMAT} {}", rules_digest(root));
            write(&state.join(STAMP), &stamp);
            write(&text, "new");
            first.unlock().unwrap();
        });

        assert_eq!(fs::read_to_string(&text).unwrap(), "new");
    }

    #[cfg(unix)]
    #[test]
    fn a_link_in_place_of_the_lock_keeps_no_outdated_text() {
        let (home, project) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let environment = EnvGuard::new(&["BURIN_HOME"]);
        environment.set("BURIN_HOME", home.path());
        let state = project.path().join(".harn");
        let text = state.join("metadata/facts/entries.json");
        write(&text, "old");
        let other = home.path().join("other");
        std::os::unix::fs::symlink(&other, state.join(format!("{STAMP}.lock"))).unwrap();

        discard_outdated(project.path(), &state);

        assert!(!text.exists() && !other.exists());
    }

    #[cfg(unix)]
    #[test]
    fn a_link_is_removed_and_not_followed() {
        let (home, project) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let environment = EnvGuard::new(&["BURIN_HOME"]);
        environment.set("BURIN_HOME", home.path());
        let other = tempfile::tempdir().unwrap();
        let file = other.path().join("facts/entries.json");
        write(&file, "text");
        let state = project.path().join(".harn");
        fs::create_dir(&state).unwrap();
        std::os::unix::fs::symlink(other.path(), state.join("metadata")).unwrap();

        discard_outdated(project.path(), &state);

        assert!(file.exists() && !state.join("metadata").exists());
    }
}
