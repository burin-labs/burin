//! Post-turn edit review pane data (`/review`, #2218).
//!
//! Glue between the files the host kept ([`ReviewedFile`]) and the pure review
//! surfaces: [`burin_tui_state::ReviewStore`] (files and per-hunk marks) and
//! `burin_tui_render::review` (the two-pane renderer over [`FileDiff`]s). The
//! diffs are made from the files' real text, never from a tool's input.

use std::collections::{BTreeMap, BTreeSet};

use burin_tui_host::{FileState, LeftAlone, ReviewedFile};
use burin_tui_protocol::ReviewChangeset;
use burin_tui_render::{FileDiff, ReviewViewState};
use burin_tui_state::{ReviewStore, TimelineStore, ToolStatus};

/// Review evidence captured before cancellation seals in-flight tool rows.
#[derive(Debug, Default)]
pub(crate) struct CancelledEditDisclosure {
    pub completed_paths: Vec<String>,
    pub interrupted_paths: Vec<String>,
}

/// Owned review-pane state: the changed files, their diffs and marks, and the
/// focus/scroll cursor.
#[derive(Clone, Debug, Default)]
pub struct ReviewPane {
    /// Files that can be marked, with their per-hunk marks (path-keyed).
    pub store: ReviewStore,
    /// Diffs, one per path in the store (the renderer joins on path).
    pub diffs: Vec<FileDiff>,
    /// Focus cursor + vertical scroll for the overlay.
    pub view: ReviewViewState,
    /// Every file the agent changed this turn, as the host kept it.
    files: Vec<ReviewedFile>,
    /// Which of the host's lists `files` is.
    pub(crate) seen_version: u64,
    /// Paths of announced edit tool calls, by tool-call id.
    running_edits: BTreeMap<String, String>,
    /// Pre-turn Git checkpoint id for reverting the whole agent run.
    run_checkpoint_id: Option<String>,
    /// Harn-owned semantic summary for the current turn.
    changeset: Option<ReviewChangeset>,
    /// Paths commands changed this turn, by their censuses. These have no diff,
    /// so they are disclosed but never staged.
    command_changed_paths: BTreeSet<String>,
    /// A command this turn may have changed files that are not listed: its
    /// census was cut short, or it took none.
    unlisted_command_changes: bool,
}

/// Whether the file has a diff to mark. One that changed again since has, and is
/// refused only when its change is taken back.
fn has_diff(file: &ReviewedFile) -> bool {
    matches!(file.left_alone(), None | Some(LeftAlone::ChangedSince))
}

impl ReviewPane {
    /// Remember which file an announced edit tool call is about.
    pub fn record_running_edit(&mut self, tool_call_id: &str, path: &str) {
        self.running_edits
            .insert(tool_call_id.to_string(), path.to_string());
    }

    /// Take in the host's list. Marks stay on a file whose change is the same.
    pub fn set_files(&mut self, files: Vec<ReviewedFile>) {
        for old in std::mem::take(&mut self.files) {
            if !files.contains(&old) {
                self.store.remove_file(&old.path);
                self.diffs.retain(|diff| diff.path != old.path);
            }
        }
        self.files = files;
    }

    /// Make the diffs that are still missing, which only an open review needs,
    /// and keep the cursor on one of them.
    pub fn show(&mut self) {
        for file in self.files.iter().filter(|file| has_diff(file)) {
            if self.store.file(&file.path).is_none() {
                let diff = FileDiff::between(
                    &file.path,
                    file.before.text(),
                    file.after.text(),
                    file.before == FileState::Absent,
                );
                self.store.stage_file(&file.path, diff.hunks.len());
                self.diffs.push(diff);
            }
        }
        let last = self.store.len().saturating_sub(1);
        self.view.selected_file = self.view.selected_file.min(last);
        let hunks = self.focused_diff().map(|d| d.hunks.len()).unwrap_or(0);
        self.view.selected_hunk = self.view.selected_hunk.min(hunks.saturating_sub(1));
    }

    /// Every changed file, with those the review can only name.
    pub fn files(&self) -> &[ReviewedFile] {
        &self.files
    }

    /// Files with marks, each with its text after taking the marked changes
    /// back. `None` stands for the whole file as it was.
    pub(crate) fn taken_back(&self) -> Vec<(ReviewedFile, Option<String>)> {
        self.store
            .files_with_discards()
            .filter_map(|marks| {
                let file = self.files.iter().find(|file| file.path == marks.path)?;
                let diff = self.diffs.iter().find(|diff| diff.path == marks.path)?;
                let (before, after) = (file.before.text(), file.after.text());
                let part = (!marks.is_fully_discarded())
                    .then(|| diff.without(before, after, marks.discarded_hunks()));
                Some((file.clone(), part))
            })
            .collect()
    }

    /// Changed files without a diff to mark, in sentences.
    pub fn notes(&self) -> Vec<String> {
        let mut elsewhere = Vec::new();
        let mut notes = Vec::new();
        for file in self.files.iter().filter(|file| !has_diff(file)) {
            match file.left_alone() {
                Some(LeftAlone::Elsewhere) | None => elsewhere.push(file.path.as_str()),
                Some(why) => notes.push(left_alone_sentence(&file.path, why)),
            }
        }
        if !elsewhere.is_empty() {
            notes.push(left_alone_sentence(
                &elsewhere.join(", "),
                &LeftAlone::Elsewhere,
            ));
        }
        notes
    }

    /// Reset the pane for a new turn (mirrors the TS `clearTurn`).
    pub fn clear_turn(&mut self) {
        *self = Self::default();
    }

    /// Attach the pre-turn checkpoint id that can revert the entire run.
    pub fn set_run_checkpoint_id(&mut self, checkpoint_id: Option<String>) {
        self.run_checkpoint_id = checkpoint_id;
    }

    /// Replace the current turn's Harn-owned semantic summary.
    pub fn set_changeset(&mut self, changeset: ReviewChangeset) {
        self.changeset = Some(changeset);
    }

    /// Current turn's semantic summary, when Harn emitted one.
    pub fn changeset(&self) -> Option<&ReviewChangeset> {
        self.changeset.as_ref()
    }

    /// Pre-turn checkpoint id for the current review window, if one exists.
    pub fn run_checkpoint_id(&self) -> Option<&str> {
        self.run_checkpoint_id.as_deref()
    }

    /// Number of files staged for review.
    pub fn staged_file_count(&self) -> usize {
        self.files.iter().filter(|file| has_diff(file)).count()
    }

    /// Record what one finished command reported changing. `None` is a command
    /// with no census, which may have changed anything.
    pub(crate) fn record_command_census(
        &mut self,
        census: Option<burin_tui_protocol::CommandCensus>,
    ) {
        let Some(census) = census else {
            self.unlisted_command_changes = true;
            return;
        };
        self.unlisted_command_changes |= census.more > 0;
        self.command_changed_paths.extend(census.changed_paths);
    }

    /// Every path this turn is known to have changed: the agent's edits and
    /// command changes together, sorted by path.
    pub fn turn_changed_paths(&self) -> Vec<String> {
        let mut paths = self.command_changed_paths.clone();
        paths.extend(self.files.iter().map(|file| file.path.clone()));
        paths.into_iter().collect()
    }

    /// Whether a command this turn may have changed files the turn's path list
    /// does not name, so a count of that list would not be a measured number.
    pub fn has_unlisted_command_changes(&self) -> bool {
        self.unlisted_command_changes
    }

    /// Separate completed review entries from still-running edits. Approval
    /// waits have not authorized a write, and a finished call is no longer
    /// running, whatever came of it.
    pub(crate) fn cancellation_disclosure(
        &self,
        timeline: &TimelineStore,
    ) -> CancelledEditDisclosure {
        let interrupted: BTreeSet<_> = self
            .running_edits
            .iter()
            .filter(|(id, _)| {
                timeline.tool_call(id).is_some_and(|entry| {
                    entry.status == ToolStatus::Running && entry.approval_wait_started_at.is_none()
                })
            })
            .map(|(_, path)| path.clone())
            .collect();
        CancelledEditDisclosure {
            completed_paths: self.files.iter().map(|file| file.path.clone()).collect(),
            interrupted_paths: interrupted.into_iter().collect(),
        }
    }

    /// Workspace path of the focused file, if any (store iteration order is
    /// path-sorted, matching the renderer's file list).
    pub fn focused_path(&self) -> Option<&str> {
        self.store
            .iter()
            .nth(self.view.selected_file)
            .map(|file| file.path.as_str())
    }

    /// Move the file focus by a signed delta, clamped to the staged list.
    /// Switching files resets the hunk focus and scroll.
    pub fn move_file(&mut self, delta: i32) {
        let len = self.store.len();
        if len == 0 {
            return;
        }
        let next = clamp_move(self.view.selected_file, delta, len);
        if next != self.view.selected_file {
            self.view.selected_file = next;
            self.view.selected_hunk = 0;
            self.view.scroll = 0;
        }
    }

    /// Move the hunk focus by a signed delta within the focused file, clamped,
    /// and scroll the diff body so the focused hunk header is visible.
    pub fn move_hunk(&mut self, delta: i32) {
        let Some(hunk_count) = self.focused_diff().map(|diff| diff.hunks.len()) else {
            return;
        };
        if hunk_count == 0 {
            return;
        }
        self.view.selected_hunk = clamp_move(self.view.selected_hunk, delta, hunk_count);
        self.scroll_focused_hunk_into_view();
    }

    /// Adjust the diff scroll by a signed line delta (page up/down).
    pub fn scroll_by(&mut self, delta: i32) {
        self.view.scroll = clamp_signed_add(self.view.scroll, delta);
    }

    /// Toggle the discard flag on the focused hunk. Returns the new flag state
    /// (`true` = now marked for revert), or `None` when nothing is focused.
    pub fn toggle_focused_hunk(&mut self) -> Option<bool> {
        let path = self.focused_path()?.to_string();
        self.store.toggle_hunk(&path, self.view.selected_hunk)
    }

    /// Clear every discard mark across all staged files (`undoAllReverts`).
    pub fn accept_all(&mut self) {
        self.store.accept_all();
    }

    /// `true` when any staged hunk is marked for discard.
    pub fn has_pending_discards(&self) -> bool {
        self.store.has_pending_discards()
    }

    /// Toggle the syntax-aware / difftastic-style structural diff overlay
    /// (#1506). Returns the new state (`true` = structural overlay on). The
    /// flag is pure presentation: the same parsed diff renders flat or richly,
    /// so it never touches the staged set or the stage/apply path.
    pub fn toggle_structural(&mut self) -> bool {
        self.view.structural = !self.view.structural;
        self.view.structural
    }

    fn focused_diff(&self) -> Option<&FileDiff> {
        let path = self.focused_path()?;
        self.diffs.iter().find(|diff| diff.path == path)
    }

    /// Scroll so the focused hunk's header row sits near the top of the diff
    /// view. Row layout mirrors `render_diff_view`: one summary line, one blank
    /// line, then each hunk contributes a header row plus its body rows.
    fn scroll_focused_hunk_into_view(&mut self) {
        let Some(diff) = self.focused_diff() else {
            return;
        };
        let mut row = 2usize; // summary line + blank line
        for hunk in diff.hunks.iter().take(self.view.selected_hunk) {
            row += 1 + hunk.lines.len();
        }
        self.view.scroll = row.saturating_sub(2);
    }
}

/// Why a file was left as it is, for the person.
pub(crate) fn left_alone_sentence(path: &str, why: &LeftAlone) -> String {
    match why {
        LeftAlone::ChangedSince => burin_tui_util::localized_format!(
            "{path} has changed since. It was left alone.",
            path = path
        ),
        LeftAlone::TooLarge => {
            burin_tui_util::localized_format!("{path} is too large to take back here.", path = path)
        }
        LeftAlone::NotText => {
            burin_tui_util::localized_format!("{path} is not text. It was left alone.", path = path)
        }
        LeftAlone::Elsewhere => {
            burin_tui_util::localized_format!("Other files changed too: {path}", path = path)
        }
        LeftAlone::Failed(error) => burin_tui_util::localized_format!(
            "Could not write reviewed file {path}: {error}",
            path = path,
            error = error
        ),
    }
}

fn clamp_move(current: usize, delta: i32, len: usize) -> usize {
    debug_assert!(len > 0);
    clamp_signed_add(current.min(len - 1), delta).min(len - 1)
}

fn clamp_signed_add(current: usize, delta: i32) -> usize {
    let next = current as i64 + i64::from(delta);
    usize::try_from(next.max(0)).unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::core::tests::{changed_file, TWO_CHANGES};

    #[test]
    fn navigation_clamps_and_toggles() {
        let mut pane = ReviewPane::default();
        pane.set_files(vec![changed_file("a.rs"), changed_file("b.rs")]);
        pane.show();

        // Hunk nav within a.rs (path-sorted first).
        assert_eq!(pane.focused_path(), Some("a.rs"));
        pane.move_hunk(1);
        assert_eq!(pane.view.selected_hunk, 1);
        pane.move_hunk(5);
        assert_eq!(pane.view.selected_hunk, 1, "clamped to last hunk");
        assert_eq!(pane.toggle_focused_hunk(), Some(true));
        assert!(pane.store.file("a.rs").unwrap().is_hunk_discarded(1));

        // File nav resets hunk focus + scroll.
        pane.move_file(1);
        assert_eq!(pane.focused_path(), Some("b.rs"));
        assert_eq!(pane.view.selected_hunk, 0);
        assert_eq!(pane.view.scroll, 0);
        pane.move_file(-9);
        assert_eq!(pane.focused_path(), Some("a.rs"));

        // Accept-all clears the marks.
        pane.accept_all();
        assert!(!pane.has_pending_discards());
    }

    #[test]
    fn a_mark_takes_back_its_own_change_and_survives_another_file() {
        let edited = changed_file("a.rs");
        let mut pane = ReviewPane::default();
        pane.set_files(vec![edited.clone()]);
        assert!(pane.diffs.is_empty(), "nobody is looking yet");
        pane.show();
        assert_eq!(pane.diffs[0].hunks[1].new_start, 6);
        pane.store.toggle_hunk("a.rs", 1);
        pane.set_files(vec![edited, changed_file("b.rs")]);

        let taken = pane.taken_back();
        assert_eq!(taken.len(), 1);
        assert_eq!(taken[0].1, Some(TWO_CHANGES[1].replace('y', "x")));
        pane.store.toggle_hunk("a.rs", 0);
        assert_eq!(pane.taken_back()[0].1, None, "the whole file");

        pane.set_files(vec![changed_file("a.rs")]);
        assert!(!pane.has_pending_discards(), "a new edit has no marks");
    }
}
