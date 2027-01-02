//! The files the agent changed this turn, as they were before and after, so
//! that `/review` can show the change and put a file back.
//!
//! The text lives in this process only. The pipeline names a path and never
//! sends the text, because a host call can be recorded.

use std::collections::{BTreeMap, HashMap};
use std::fs::{self, Permissions};
use std::io::ErrorKind;
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;
use std::time::SystemTime;

use super::HostSessionControls;

/// A diff of more text than this is no help to a reader.
const MAX_FILE_BYTES: u64 = 1024 * 1024;
/// What one turn may hold in memory, across all its files.
const MAX_TURN_BYTES: u64 = 64 * 1024 * 1024;

/// Why the review leaves a file alone.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LeftAlone {
    /// Someone else changed it, between two of the agent's edits or after them.
    ChangedSince,
    TooLarge,
    NotText,
    /// Changed in a way the review did not see, or not a plain file.
    Elsewhere,
    Failed(String),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum FileState {
    Absent,
    Text(Arc<str>, Permissions),
    /// Not kept. Size and time still tell whether it changed.
    Unkept(LeftAlone, u64, Option<SystemTime>),
}

impl FileState {
    fn read(path: &Path, limit: u64) -> Self {
        let plain = match fs::symlink_metadata(path) {
            Ok(metadata) => metadata.is_file(),
            Err(error) if error.kind() == ErrorKind::NotFound => return Self::Absent,
            Err(_) => false,
        };
        let Ok(metadata) = fs::metadata(path) else {
            return Self::Unkept(LeftAlone::Elsewhere, 0, None);
        };
        let unkept = |why| Self::Unkept(why, metadata.len(), metadata.modified().ok());
        if !plain {
            return unkept(LeftAlone::Elsewhere);
        }
        if metadata.len() > limit {
            return unkept(LeftAlone::TooLarge);
        }
        match burin_tui_durable_file::read(path).map(String::from_utf8) {
            Ok(Ok(text)) if !text.contains('\0') => Self::Text(text.into(), metadata.permissions()),
            Ok(_) => unkept(LeftAlone::NotText),
            Err(_) => unkept(LeftAlone::Elsewhere),
        }
    }

    /// The text to compare: a file that is not there has none.
    pub fn text(&self) -> &str {
        match self {
            Self::Text(text, _) => text,
            Self::Absent | Self::Unkept(..) => "",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ReviewedFile {
    /// Relative to the project, or whole in another folder the person added.
    pub path: String,
    location: PathBuf,
    pub before: FileState,
    pub after: FileState,
    left_alone: Option<LeftAlone>,
}

impl ReviewedFile {
    /// Why this file cannot be put back, as far as the turn itself can tell.
    pub fn left_alone(&self) -> Option<&LeftAlone> {
        let unkept = [&self.before, &self.after]
            .into_iter()
            .find_map(|state| match state {
                FileState::Unkept(why, ..) => Some(why),
                _ => None,
            });
        match &self.left_alone {
            Some(LeftAlone::ChangedSince) => unkept.or(self.left_alone.as_ref()),
            Some(why) => Some(why),
            None => unkept,
        }
    }

    /// Put the file back as it was, or write `part`, the text with only some
    /// changes taken back. Writes only over exactly what the agent left.
    pub fn put_back(&self, part: Option<&str>) -> Result<(), LeftAlone> {
        if let Some(why) = self.left_alone() {
            return Err(why.clone());
        }
        if settle(&self.location).as_deref() != Some(&self.location)
            || FileState::read(&self.location, MAX_FILE_BYTES) != self.after
        {
            return Err(LeftAlone::ChangedSince);
        }
        let failed = |error: &dyn std::fmt::Display| LeftAlone::Failed(error.to_string());
        let text = match (&self.before, part) {
            (FileState::Absent, None) => {
                return fs::remove_file(&self.location).map_err(|error| failed(&error));
            }
            (before, part) => part.unwrap_or(before.text()),
        };
        // The agent may have removed the last file of a folder.
        if let Some(folder) = self.location.parent() {
            fs::create_dir_all(folder).map_err(|error| failed(&error))?;
        }
        burin_tui_durable_file::Replace::new(&self.location)
            .user_file()
            .prepare_nofollow()
            .and_then(|file| file.bytes(text.as_bytes()))
            .map_err(|error| failed(&error))?;
        match (&self.before, &self.after) {
            (FileState::Text(_, before), FileState::Text(_, after)) if before == after => Ok(()),
            (FileState::Text(_, before), _) => {
                fs::set_permissions(&self.location, before.clone()).map_err(|error| failed(&error))
            }
            _ => Ok(()),
        }
    }
}

/// The one real place a name leads to, without following the name itself: a
/// write replaces that name, whatever links lead to its folder.
fn settle(path: &Path) -> Option<PathBuf> {
    let mut missing = vec![path.file_name()?];
    let mut folder = path.parent()?;
    loop {
        match fs::canonicalize(folder) {
            Ok(folder) => return Some(missing.iter().rev().fold(folder, |at, name| at.join(name))),
            Err(error) if error.kind() == ErrorKind::NotFound => {
                missing.push(folder.file_name()?);
                folder = folder.parent()?;
            }
            Err(_) => return None,
        }
    }
}

#[derive(Debug, Default)]
pub(super) struct ReviewFiles {
    /// Only an app with a review keeps anything.
    on: bool,
    /// Counts changes of `files`, so a reader can skip an unchanged list.
    version: u64,
    files: BTreeMap<PathBuf, ReviewedFile>,
    /// Files with an edit under way: their name and how they were before it.
    started: HashMap<PathBuf, (String, FileState)>,
}

impl ReviewFiles {
    fn room(&self) -> u64 {
        let held: usize = self
            .files
            .values()
            .map(|file| file.before.text().len() + file.after.text().len())
            .sum();
        MAX_TURN_BYTES
            .saturating_sub(held as u64)
            .min(MAX_FILE_BYTES)
    }

    fn finish(&mut self, location: PathBuf, path: String) {
        let now = FileState::read(&location, self.room());
        let before = self.started.remove(&location).map(|(_, before)| before);
        if before.as_ref() == Some(&now) {
            return; // Refused, failed, or nothing to change.
        }
        self.version += 1;
        let file = self
            .files
            .entry(location.clone())
            .or_insert_with(|| ReviewedFile {
                path,
                location: location.clone(),
                before: before.clone().unwrap_or_else(|| now.clone()),
                after: before.clone().unwrap_or_else(|| now.clone()),
                left_alone: None,
            });
        match before {
            None => file.left_alone = Some(LeftAlone::Elsewhere),
            Some(before) if before != file.after && file.left_alone.is_none() => {
                file.left_alone = Some(LeftAlone::ChangedSince);
            }
            Some(_) => {}
        }
        file.after = now;
        if file.before == file.after && file.left_alone().is_none() {
            self.files.remove(&location);
        }
    }
}

impl HostSessionControls {
    fn review(&self) -> std::sync::MutexGuard<'_, ReviewFiles> {
        self.state.review.lock().expect("review files")
    }

    /// Keep what `/review` needs. A run without a review never calls this.
    pub fn start_keeping_for_review(&self) {
        self.review().on = true;
    }

    /// The agent is about to change `path`, or is done with it (`written`),
    /// whatever came of it. `folders` holds the project first.
    pub fn keep_for_review(&self, folders: &[PathBuf], path: &str, written: bool) {
        let mut review = self.review();
        let Some(project) = folders.first().filter(|_| review.on) else {
            return;
        };
        let Some(location) = settle(&project.join(path)) else {
            return;
        };
        if !folders.iter().any(|folder| location.starts_with(folder)) {
            return;
        }
        let path = match location.strip_prefix(project) {
            Ok(inside) => inside
                .components()
                .map(|part: Component| part.as_os_str().to_string_lossy())
                .collect::<Vec<_>>()
                .join("/"),
            Err(_) => location.to_string_lossy().into_owned(),
        };
        if written {
            review.finish(location, path);
        } else {
            let now = FileState::read(&location, review.room());
            review.started.insert(location, (path, now));
        }
    }

    /// A stopped edit that did change its file never says that it is done.
    pub fn finish_stopped_edits(&self) {
        let mut review = self.review();
        for (location, (path, _)) in review.started.clone() {
            review.finish(location, path);
        }
    }

    /// The turn's changed files, unless the list is still the one `seen`.
    pub fn reviewed_files(&self, seen: &mut u64) -> Option<Vec<ReviewedFile>> {
        let review = self.review();
        if std::mem::replace(seen, review.version) == review.version {
            return None;
        }
        Some(review.files.values().cloned().collect())
    }

    /// Forget every file except those named in `keep`.
    pub fn forget_reviewed_files(&self, keep: &[String]) {
        let mut review = self.review();
        review.version += 1;
        review.started.clear();
        review.files.retain(|_, file| keep.contains(&file.path));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Project {
        _dir: tempfile::TempDir,
        root: PathBuf,
        controls: HostSessionControls,
    }

    impl Project {
        fn new() -> Self {
            let dir = tempfile::tempdir().unwrap();
            let root = fs::canonicalize(dir.path()).unwrap();
            let controls = HostSessionControls::default();
            controls.start_keeping_for_review();
            Self {
                _dir: dir,
                root,
                controls,
            }
        }

        fn mark(&self, path: &str, written: bool) {
            self.controls
                .keep_for_review(std::slice::from_ref(&self.root), path, written);
        }

        fn edit(&self, path: &str, bytes: impl AsRef<[u8]>) {
            self.mark(path, false);
            fs::write(self.root.join(path), bytes).unwrap();
            self.mark(path, true);
        }

        fn files(&self) -> Vec<ReviewedFile> {
            let mut never_seen = u64::MAX;
            self.controls
                .reviewed_files(&mut never_seen)
                .expect("a version")
        }
    }

    #[test]
    fn a_refused_edit_is_no_change_and_its_text_is_forgotten() {
        let project = Project::new();
        let file = project.root.join("a.txt");
        fs::write(&file, "before\n").unwrap();
        project.mark("a.txt", false);
        project.mark("a.txt", true);
        assert!(project.files().is_empty());

        // The person changes the file, then a rename reports it.
        fs::write(&file, "the person's text\n").unwrap();
        project.mark("a.txt", true);
        let files = project.files();
        assert_eq!(files[0].left_alone(), Some(&LeftAlone::Elsewhere));
        assert_eq!(files[0].put_back(None), Err(LeftAlone::Elsewhere));
        assert_eq!(fs::read_to_string(&file).unwrap(), "the person's text\n");
    }

    #[test]
    fn an_edit_cut_off_before_its_end_does_not_blame_the_person() {
        let project = Project::new();
        let file = project.root.join("a.txt");
        fs::write(&file, "one\n").unwrap();
        project.mark("a.txt", false);
        fs::write(&file, "two\n").unwrap();
        project.edit("a.txt", "three\n");
        let files = project.files();
        assert_eq!(files[0].left_alone(), None);
        files[0].put_back(None).unwrap();
        assert_eq!(fs::read_to_string(&file).unwrap(), "two\n");
    }

    #[test]
    fn two_edits_go_back_to_the_start_and_an_undone_edit_is_no_change() {
        let project = Project::new();
        let file = project.root.join("a.txt");
        fs::write(&file, "one\r\ntwo").unwrap();
        project.edit("a.txt", "2\n");
        project.edit("a.txt", "3\n");
        let files = project.files();
        assert_eq!(files.len(), 1);
        files[0].put_back(None).unwrap();
        assert_eq!(fs::read(&file).unwrap(), b"one\r\ntwo");

        project.controls.forget_reviewed_files(&[]);
        project.edit("a.txt", "4\n");
        project.edit("a.txt", "one\r\ntwo");
        assert!(project.files().is_empty());
    }

    #[test]
    fn a_change_by_the_person_is_never_overwritten() {
        let project = Project::new();
        let file = project.root.join("a.txt");
        fs::write(&file, "one\n").unwrap();
        project.edit("a.txt", "two\n");
        fs::write(&file, "person\n").unwrap();
        assert_eq!(
            project.files()[0].put_back(None),
            Err(LeftAlone::ChangedSince)
        );
        // Also when the agent writes the file again afterwards.
        project.edit("a.txt", "person\nthree\n");
        assert_eq!(
            project.files()[0].put_back(Some("x")),
            Err(LeftAlone::ChangedSince)
        );
        assert_eq!(fs::read_to_string(&file).unwrap(), "person\nthree\n");
    }

    #[test]
    fn new_and_deleted_files_go_back_and_large_or_binary_ones_are_named() {
        let project = Project::new();
        project.edit("new.txt", "");
        fs::create_dir(project.root.join("old")).unwrap();
        let deleted = project.root.join("old/gone.txt");
        fs::write(&deleted, "kept").unwrap();
        project.mark("old/gone.txt", false);
        fs::remove_dir_all(project.root.join("old")).unwrap();
        project.mark("old/gone.txt", true);
        for file in project.files() {
            file.put_back(None).unwrap();
        }
        assert!(!project.root.join("new.txt").exists());
        assert_eq!(fs::read_to_string(&deleted).unwrap(), "kept");

        project.controls.forget_reviewed_files(&[]);
        project.edit("large.txt", vec![b'a'; MAX_FILE_BYTES as usize + 1]);
        project.edit("picture.png", [0u8, 159, 146, 150]);
        let why: Vec<_> = project
            .files()
            .iter()
            .map(|file| file.left_alone().cloned().unwrap())
            .collect();
        assert_eq!(why, [LeftAlone::TooLarge, LeftAlone::NotText]);
    }

    #[test]
    fn nothing_is_kept_without_a_review_or_outside_the_project() {
        let project = Project::new();
        let outside = tempfile::tempdir().unwrap();
        let other = outside.path().join("other.txt");
        project.edit(other.to_str().unwrap(), "text");
        assert!(project.files().is_empty());

        let controls = HostSessionControls::default();
        controls.keep_for_review(std::slice::from_ref(&project.root), "a.txt", true);
        assert!(controls.reviewed_files(&mut 0).is_none());
    }

    #[cfg(unix)]
    #[test]
    fn a_script_stays_executable_and_a_link_is_not_followed() {
        use std::os::unix::fs::{symlink, PermissionsExt};
        let project = Project::new();
        let script = project.root.join("run.sh");
        fs::write(&script, "one\n").unwrap();
        fs::set_permissions(&script, Permissions::from_mode(0o755)).unwrap();
        project.mark("run.sh", false);
        fs::remove_file(&script).unwrap();
        fs::write(&script, "two\n").unwrap();
        project.mark("run.sh", true);
        project.files()[0].put_back(None).unwrap();
        assert_eq!(
            fs::metadata(&script).unwrap().permissions().mode() & 0o777,
            0o755
        );

        // Put a link where the agent's file was.
        project.controls.forget_reviewed_files(&[]);
        project.edit("run.sh", "three\n");
        let target = project.root.join("target.txt");
        fs::write(&target, "three\n").unwrap();
        fs::remove_file(&script).unwrap();
        symlink(&target, &script).unwrap();
        assert_eq!(
            project.files()[0].put_back(None),
            Err(LeftAlone::ChangedSince)
        );
        assert_eq!(fs::read_to_string(&target).unwrap(), "three\n");
    }
}
