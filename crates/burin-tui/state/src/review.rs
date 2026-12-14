//! Post-execution edit review state — a light port of the TS
//! `tui/src/state/review-store.ts`.
//!
//! The TS store snapshots pre-/post-edit file content from disk, computes diff
//! hunks, drives a focus cursor through a file-list / drill-in pane, and
//! produces on-disk revert payloads. Disk I/O and hunk *computation* pull
//! `node:fs` and a diff engine; in Rust those belong to a later slice (and to
//! the engine, which already owns the diff). This port keeps the pure
//! flag-tracking the task asks for: a list of staged file edits, each with a
//! known hunk count, plus per-file and per-hunk accept / discard flags.
//!
//! "Discard" here is the TS `revertedHunks` concept (a hunk flagged to be
//! reverted from disk). "Accept" is the no-op default — a hunk is accepted
//! unless it has been flagged for discard, matching the TS comment that
//! "acceptance is the no-op default". The store tracks which hunks are flagged;
//! the engine turns flagged hunks into revert writes (the TS `drainPendingReverts`).
//!
//! Parity notes / deviations from the TS source:
//! - `recordFileEditStart` / `recordFileEditComplete` (disk snapshots) are not
//!   ported; the engine stages a [`StagedFile`] with its hunk count directly.
//! - `revertedHunks` set -> [`StagedFile::discarded_hunks`].
//! - `markRevertCurrentFile` / `markRevertAll` -> [`ReviewStore::discard_file`]
//!   / [`ReviewStore::discard_all`]; `undoAllReverts` ->
//!   [`ReviewStore::accept_all`]. Toggling one hunk -> [`ReviewStore::toggle_hunk`].
//! - The pane focus cursor, expansion set, drill-in, cancelled-write rollback,
//!   and the windowing selector are out of scope for this slice.

use std::collections::BTreeMap;
use std::collections::BTreeSet;

/// One staged file edit under review. A light projection of the TS
/// `ReviewFile` — path + hunk count + the set of hunks flagged for discard.
#[derive(Clone, Debug)]
pub struct StagedFile {
    /// Workspace-relative path.
    pub path: String,
    /// Number of diff hunks the engine computed for this file.
    pub hunk_count: usize,
    /// Indices into `0..hunk_count` flagged to be discarded (reverted).
    /// Empty = the whole file is accepted (the no-op default).
    discarded_hunks: BTreeSet<usize>,
}

impl StagedFile {
    /// Construct a staged file with all hunks accepted (none discarded).
    pub fn new(path: impl Into<String>, hunk_count: usize) -> Self {
        Self {
            path: path.into(),
            hunk_count,
            discarded_hunks: BTreeSet::new(),
        }
    }

    /// `true` when hunk `index` is flagged for discard.
    pub fn is_hunk_discarded(&self, index: usize) -> bool {
        self.discarded_hunks.contains(&index)
    }

    /// `true` when every hunk in the file is flagged for discard.
    pub fn is_fully_discarded(&self) -> bool {
        self.hunk_count > 0 && self.discarded_hunks.len() == self.hunk_count
    }

    /// `true` when at least one hunk is flagged for discard.
    pub fn has_discards(&self) -> bool {
        !self.discarded_hunks.is_empty()
    }

    /// The discarded-hunk indices, ascending.
    pub fn discarded_hunks(&self) -> impl Iterator<Item = usize> + '_ {
        self.discarded_hunks.iter().copied()
    }
}

/// Owned review state: the staged files keyed by path. Held by the app and
/// mutated via `&mut`.
#[derive(Debug, Default, Clone)]
pub struct ReviewStore {
    files: BTreeMap<String, StagedFile>,
}

impl ReviewStore {
    /// Create an empty review store.
    pub fn new() -> Self {
        Self::default()
    }

    /// Stage (or replace) a file edit with its hunk count. Replacing resets the
    /// file's discard flags, matching a fresh `recordFileEditComplete` snapshot.
    pub fn stage_file(&mut self, path: impl Into<String>, hunk_count: usize) {
        let path = path.into();
        self.files
            .insert(path.clone(), StagedFile::new(path, hunk_count));
    }

    /// Borrow a staged file by path.
    pub fn file(&self, path: &str) -> Option<&StagedFile> {
        self.files.get(path)
    }

    /// Toggle the discard flag on a single hunk. Mirrors
    /// `toggleRevertCurrentHunk`. No-op when the file/hunk is unknown; returns
    /// the new flag state (`true` = now discarded), or `None` when not found.
    pub fn toggle_hunk(&mut self, path: &str, index: usize) -> Option<bool> {
        let file = self.files.get_mut(path)?;
        if index >= file.hunk_count {
            return None;
        }
        let now_discarded = if file.discarded_hunks.remove(&index) {
            false
        } else {
            file.discarded_hunks.insert(index);
            true
        };
        Some(now_discarded)
    }

    /// Flag every hunk in a file for discard. Mirrors the "flag all" half of
    /// `markRevertCurrentFile`. No-op when the file is unknown.
    pub fn discard_file(&mut self, path: &str) {
        if let Some(file) = self.files.get_mut(path) {
            file.discarded_hunks = (0..file.hunk_count).collect();
        }
    }

    /// Clear all discard flags on a file (accept the whole file). Mirrors the
    /// "clear all" half of `markRevertCurrentFile`.
    pub fn accept_file(&mut self, path: &str) {
        if let Some(file) = self.files.get_mut(path) {
            file.discarded_hunks.clear();
        }
    }

    /// Flag every hunk in every staged file for discard. Mirrors `markRevertAll`.
    pub fn discard_all(&mut self) {
        for file in self.files.values_mut() {
            file.discarded_hunks = (0..file.hunk_count).collect();
        }
    }

    /// Clear all discard flags across every file. Mirrors `undoAllReverts`.
    pub fn accept_all(&mut self) {
        for file in self.files.values_mut() {
            file.discarded_hunks.clear();
        }
    }

    /// `true` when any staged file has at least one hunk flagged for discard.
    /// Mirrors `hasUnsavedReverts`.
    pub fn has_pending_discards(&self) -> bool {
        self.files.values().any(StagedFile::has_discards)
    }

    /// Paths with at least one discarded hunk, ascending. The engine turns
    /// these into revert writes (the TS `drainPendingReverts`).
    pub fn files_with_discards(&self) -> impl Iterator<Item = &StagedFile> {
        self.files.values().filter(|f| f.has_discards())
    }

    /// Number of staged files.
    pub fn len(&self) -> usize {
        self.files.len()
    }

    /// `true` when no files are staged.
    pub fn is_empty(&self) -> bool {
        self.files.is_empty()
    }

    /// Iterate staged files (path-sorted).
    pub fn iter(&self) -> impl Iterator<Item = &StagedFile> {
        self.files.values()
    }

    /// Drop every staged file (mirrors `clearTurn`).
    pub fn clear(&mut self) {
        self.files.clear();
    }

    pub fn remove_file(&mut self, path: &str) {
        self.files.remove(path);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stage_file_starts_fully_accepted() {
        let mut store = ReviewStore::new();
        store.stage_file("src/lib.rs", 3);
        let file = store.file("src/lib.rs").unwrap();
        assert_eq!(file.hunk_count, 3);
        assert!(!file.has_discards());
        assert!(!file.is_fully_discarded());
        assert!(!store.has_pending_discards());
    }

    #[test]
    fn toggle_hunk_flips_discard_flag() {
        let mut store = ReviewStore::new();
        store.stage_file("a.rs", 2);
        assert_eq!(store.toggle_hunk("a.rs", 0), Some(true));
        assert!(store.file("a.rs").unwrap().is_hunk_discarded(0));
        assert!(store.has_pending_discards());
        // Toggling again accepts it.
        assert_eq!(store.toggle_hunk("a.rs", 0), Some(false));
        assert!(!store.file("a.rs").unwrap().is_hunk_discarded(0));
    }

    #[test]
    fn toggle_out_of_range_or_unknown_is_none() {
        let mut store = ReviewStore::new();
        store.stage_file("a.rs", 1);
        assert_eq!(store.toggle_hunk("a.rs", 5), None);
        assert_eq!(store.toggle_hunk("missing.rs", 0), None);
    }

    #[test]
    fn discard_and_accept_file() {
        let mut store = ReviewStore::new();
        store.stage_file("a.rs", 3);
        store.discard_file("a.rs");
        let file = store.file("a.rs").unwrap();
        assert!(file.is_fully_discarded());
        assert_eq!(file.discarded_hunks().collect::<Vec<_>>(), vec![0, 1, 2]);
        store.accept_file("a.rs");
        assert!(!store.file("a.rs").unwrap().has_discards());
    }

    #[test]
    fn discard_all_and_accept_all() {
        let mut store = ReviewStore::new();
        store.stage_file("a.rs", 2);
        store.stage_file("b.rs", 1);
        store.discard_all();
        assert!(store.has_pending_discards());
        let discarded: Vec<&str> = store
            .files_with_discards()
            .map(|f| f.path.as_str())
            .collect();
        assert_eq!(discarded, ["a.rs", "b.rs"]);
        store.accept_all();
        assert!(!store.has_pending_discards());
        assert_eq!(store.files_with_discards().count(), 0);
    }

    #[test]
    fn restaging_resets_discards() {
        let mut store = ReviewStore::new();
        store.stage_file("a.rs", 2);
        store.toggle_hunk("a.rs", 1);
        assert!(store.has_pending_discards());
        // A fresh snapshot replaces the file and clears flags.
        store.stage_file("a.rs", 4);
        let file = store.file("a.rs").unwrap();
        assert_eq!(file.hunk_count, 4);
        assert!(!file.has_discards());
    }

    #[test]
    fn fully_discarded_requires_nonzero_hunks() {
        let mut store = ReviewStore::new();
        store.stage_file("empty.rs", 0);
        store.discard_file("empty.rs");
        // A zero-hunk file is never "fully discarded".
        assert!(!store.file("empty.rs").unwrap().is_fully_discarded());
    }
}
