//! Post-turn edit review pane data (`/review`, #2218).
//!
//! Glue between the agent-event stream and the pure review surfaces that
//! shipped in earlier slices: [`burin_tui_state::ReviewStore`] (staged files +
//! per-hunk discard flags) and `burin_tui_render::review` (the two-pane
//! renderer over parsed [`FileDiff`]s). The app records a *candidate* diff when
//! an edit tool call announces its input, then promotes it into the store when
//! the call completes successfully (a failed/aborted edit never reaches the
//! pane).
//!
//! The pane also plans the user's accept/discard decisions for actuation. It
//! stays pure: Harn ACP requests and disk writes are performed by the app layer,
//! while this module owns the deterministic hunk-to-file-content projection.

use std::collections::{BTreeMap, BTreeSet, HashMap};

use burin_tui_protocol::ReviewChangeset;
use burin_tui_render::{DiffHunk, DiffLineKind, DiffPreview, FileDiff, ReviewViewState};
use burin_tui_state::{ReviewStore, TimelineStore, ToolStatus};

/// Review evidence captured before cancellation seals in-flight tool rows.
#[derive(Debug, Default)]
pub(crate) struct CancelledEditDisclosure {
    pub completed_paths: Vec<String>,
    pub interrupted_paths: Vec<String>,
}

/// Direction for a local review-content patch.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum ReviewPatchDirection {
    /// Current disk content is the post-edit image; replace marked hunks with
    /// their pre-edit lines.
    RevertDiscarded,
    /// Current disk content is the pre-edit image; replace accepted hunks with
    /// their post-edit lines.
    ApplyAccepted,
}

/// Result of applying review hunks to one file body.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ReviewContentEdit {
    /// The file body to write when `delete_file` is false.
    pub content: String,
    /// Remove the file instead of writing `content`.
    pub delete_file: bool,
}

/// Staged-mode plan: accepted files can be committed through Harn, discarded
/// files can be dropped through Harn, and partially accepted files need a local
/// accepted-hunk write after dropping their staged overlay.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct ReviewStagedApplyPlan {
    pub commit_paths: Vec<String>,
    pub discard_paths: Vec<String>,
    pub patch_paths: Vec<String>,
}

/// Live-mode plan: whole-file discards restore Harn snapshots by tool call,
/// while partial discards become local inverse-patch writes.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct ReviewLiveApplyPlan {
    pub restore_paths_by_tool_call: BTreeMap<String, Vec<String>>,
    pub patch_paths: Vec<String>,
}

/// Owned review-pane state: the staged-file store, the parsed diff bodies the
/// renderer consumes, the focus/scroll cursor, and the per-tool-call candidate
/// diffs awaiting a terminal status.
#[derive(Clone, Debug, Default)]
pub struct ReviewPane {
    /// Staged files + per-hunk discard flags (path-keyed).
    pub store: ReviewStore,
    /// Parsed diff bodies, one per staged path (the renderer joins on path).
    pub diffs: Vec<FileDiff>,
    /// Focus cursor + vertical scroll for the overlay.
    pub view: ReviewViewState,
    /// Diff previews recorded from in-flight edit tool calls, keyed by
    /// tool-call id. Promoted on success, dropped on failure.
    pending: HashMap<String, DiffPreview>,
    /// Source tool-call id for each staged path. Whole-file live discards use
    /// this to reuse Harn's snapshot restore seam.
    sources: HashMap<String, String>,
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

impl ReviewPane {
    /// Remember an in-flight edit tool call's diff preview. Later inputs for
    /// the same call replace earlier ones (the last announced input wins).
    pub fn record_candidate(&mut self, tool_call_id: &str, preview: DiffPreview) {
        self.pending.insert(tool_call_id.to_string(), preview);
    }

    /// Promote a completed edit tool call's candidate into the store. Returns
    /// `true` when a file was (re)staged. Re-editing a path replaces its diff
    /// and resets its discard flags, matching `ReviewStore::stage_file`.
    pub fn commit_candidate(&mut self, tool_call_id: &str) -> bool {
        let Some(preview) = self.pending.remove(tool_call_id) else {
            return false;
        };
        let diff = FileDiff::parse(&preview.path, &preview.unified_diff);
        self.store.stage_file(&diff.path, diff.hunks.len());
        self.diffs.retain(|existing| existing.path != diff.path);
        self.sources
            .insert(diff.path.clone(), tool_call_id.to_string());
        self.diffs.push(diff);
        self.clamp_view();
        true
    }

    /// Drop a failed/aborted edit tool call's candidate without staging it.
    pub fn drop_candidate(&mut self, tool_call_id: &str) {
        self.pending.remove(tool_call_id);
    }

    /// Reset the pane for a new turn (mirrors the TS `clearTurn`).
    pub fn clear_turn(&mut self) {
        *self = Self::default();
    }

    pub(crate) fn retain_paths(&mut self, paths: &[String]) {
        let removed: Vec<_> = self
            .store
            .iter()
            .filter(|file| !paths.contains(&file.path))
            .map(|file| file.path.clone())
            .collect();
        for path in removed {
            self.remove_path(&path);
        }
        self.clamp_view();
    }

    pub(crate) fn confirm_restored_paths(&mut self, tool_call_id: &str, paths: &[String]) {
        let mut removed = false;
        for path in paths {
            if self
                .sources
                .get(path)
                .is_some_and(|source| source == tool_call_id)
            {
                self.remove_path(path);
                removed = true;
            }
        }
        if removed && self.store.is_empty() && self.pending.is_empty() {
            self.clear_turn();
        } else {
            self.clamp_view();
        }
    }

    fn remove_path(&mut self, path: &str) {
        self.store.remove_file(path);
        self.diffs.retain(|diff| diff.path != path);
        self.sources.remove(path);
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
        self.store.len()
    }

    /// Workspace-relative paths staged for the current turn, sorted by path.
    /// This is the authoritative disclosure set used by both `/review` and the
    /// failed-turn recovery notice.
    pub fn staged_paths(&self) -> impl Iterator<Item = &str> {
        self.store.iter().map(|file| file.path.as_str())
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

    /// Every path this turn is known to have changed: staged edits and command
    /// changes together, sorted by path.
    pub fn turn_changed_paths(&self) -> Vec<String> {
        let mut paths: BTreeSet<&str> = self.staged_paths().collect();
        paths.extend(self.command_changed_paths.iter().map(String::as_str));
        paths.into_iter().map(str::to_string).collect()
    }

    /// Whether a command this turn may have changed files the turn's path list
    /// does not name, so a count of that list would not be a measured number.
    pub fn has_unlisted_command_changes(&self) -> bool {
        self.unlisted_command_changes
    }

    /// Separate completed review entries from still-running edit candidates.
    /// Approval waits have not authorized a write, and terminal failures are
    /// not completion evidence. Paths come from the existing diff owner, not
    /// tool-name guesses or truncated argument summaries.
    pub(crate) fn cancellation_disclosure(
        &self,
        timeline: &TimelineStore,
    ) -> CancelledEditDisclosure {
        let mut interrupted_paths: Vec<_> = self
            .pending
            .iter()
            .filter(|(id, _)| {
                timeline.tool_call(id).is_some_and(|entry| {
                    entry.status == ToolStatus::Running && entry.approval_wait_started_at.is_none()
                })
            })
            .map(|(_, preview)| preview.path.clone())
            .collect();
        interrupted_paths.sort();
        interrupted_paths.dedup();
        CancelledEditDisclosure {
            completed_paths: self.staged_paths().map(str::to_string).collect(),
            interrupted_paths,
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

    /// Build the staged-FS actuation plan for the current marks.
    pub(crate) fn staged_apply_plan(&self) -> ReviewStagedApplyPlan {
        let mut plan = ReviewStagedApplyPlan::default();
        for file in self.store.iter() {
            if file.is_fully_discarded() {
                plan.discard_paths.push(file.path.clone());
            } else if file.has_discards() {
                plan.discard_paths.push(file.path.clone());
                plan.patch_paths.push(file.path.clone());
            } else {
                plan.commit_paths.push(file.path.clone());
            }
        }
        plan
    }

    /// Build the live-filesystem actuation plan for the current marks.
    pub(crate) fn live_apply_plan(&self) -> ReviewLiveApplyPlan {
        let mut plan = ReviewLiveApplyPlan::default();
        for file in self.store.iter() {
            if file.is_fully_discarded() {
                if let Some(tool_call_id) = self.sources.get(&file.path) {
                    plan.restore_paths_by_tool_call
                        .entry(tool_call_id.clone())
                        .or_default()
                        .push(file.path.clone());
                } else {
                    plan.patch_paths.push(file.path.clone());
                }
            } else if file.has_discards() {
                plan.patch_paths.push(file.path.clone());
            }
        }
        plan
    }

    /// Compute the local file body after applying the selected review hunks in
    /// `direction`. The caller supplies the current file content from disk; a
    /// missing file is represented as `None`.
    pub(crate) fn patch_for_path(
        &self,
        path: &str,
        current: Option<&str>,
        direction: ReviewPatchDirection,
    ) -> Result<ReviewContentEdit, String> {
        let file = self
            .store
            .file(path)
            .ok_or_else(|| format!("No reviewed file found for {path}."))?;
        let diff = self
            .diffs
            .iter()
            .find(|diff| diff.path == path)
            .ok_or_else(|| format!("No review diff found for {path}."))?;
        let selected = selected_hunk_indices(file, direction);
        if selected.is_empty() {
            return Ok(ReviewContentEdit {
                content: current.unwrap_or_default().to_string(),
                delete_file: false,
            });
        }

        let mut image = TextImage::parse(current.unwrap_or_default());
        let mut hunks = selected
            .into_iter()
            .map(|index| {
                diff.hunks
                    .get(index)
                    .map(|hunk| (index, hunk))
                    .ok_or_else(|| {
                        format!("Review diff for {path} no longer has hunk {}.", index + 1)
                    })
            })
            .collect::<Result<Vec<_>, _>>()?;
        hunks.sort_by(|(left_index, left), (right_index, right)| {
            hunk_start_line(right, direction)
                .cmp(&hunk_start_line(left, direction))
                .then_with(|| right_index.cmp(left_index))
        });

        for (index, hunk) in hunks {
            let expected = hunk_expected_lines(hunk, direction);
            let replacement = hunk_replacement_lines(hunk, direction);
            let start = hunk_start_line(hunk, direction).saturating_sub(1);
            let end = start.saturating_add(expected.len());
            if end > image.lines.len() || image.lines[start..end] != expected[..] {
                return Err(burin_tui_util::localized_format!("Cannot apply review decision for {path} hunk {}: current file no longer matches the reviewed diff.",
                    index + 1, path = path));
            }
            image.lines.splice(start..end, replacement);
        }

        let delete_file = matches!(direction, ReviewPatchDirection::RevertDiscarded)
            && file.is_fully_discarded()
            && diff.is_new_file
            && diff_is_pure_addition(diff)
            && image.lines.is_empty();
        Ok(ReviewContentEdit {
            content: image.render(),
            delete_file,
        })
    }

    /// Clamp the focus cursor against the current staged set (used when the
    /// overlay opens after the set changed since the last view).
    pub fn clamp_view(&mut self) {
        let files = self.store.len();
        if files == 0 {
            self.view = ReviewViewState::default();
            return;
        }
        self.view.selected_file = self.view.selected_file.min(files - 1);
        let hunks = self.focused_diff().map(|d| d.hunks.len()).unwrap_or(0);
        self.view.selected_hunk = self.view.selected_hunk.min(hunks.saturating_sub(1));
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

fn clamp_move(current: usize, delta: i32, len: usize) -> usize {
    debug_assert!(len > 0);
    clamp_signed_add(current.min(len - 1), delta).min(len - 1)
}

fn clamp_signed_add(current: usize, delta: i32) -> usize {
    let next = current as i64 + i64::from(delta);
    usize::try_from(next.max(0)).unwrap_or(0)
}

fn selected_hunk_indices(
    file: &burin_tui_state::StagedFile,
    direction: ReviewPatchDirection,
) -> Vec<usize> {
    match direction {
        ReviewPatchDirection::RevertDiscarded => file.discarded_hunks().collect(),
        ReviewPatchDirection::ApplyAccepted => (0..file.hunk_count)
            .filter(|index| !file.is_hunk_discarded(*index))
            .collect(),
    }
}

fn hunk_start_line(hunk: &DiffHunk, direction: ReviewPatchDirection) -> usize {
    match direction {
        ReviewPatchDirection::RevertDiscarded => hunk.new_start,
        ReviewPatchDirection::ApplyAccepted => hunk.old_start,
    }
}

fn hunk_expected_lines(hunk: &DiffHunk, direction: ReviewPatchDirection) -> Vec<String> {
    hunk.lines
        .iter()
        .filter_map(|line| match (direction, line.kind) {
            (
                ReviewPatchDirection::RevertDiscarded,
                DiffLineKind::Context | DiffLineKind::Added,
            )
            | (
                ReviewPatchDirection::ApplyAccepted,
                DiffLineKind::Context | DiffLineKind::Removed,
            ) => Some(line.text.clone()),
            _ => None,
        })
        .collect()
}

fn hunk_replacement_lines(hunk: &DiffHunk, direction: ReviewPatchDirection) -> Vec<String> {
    hunk.lines
        .iter()
        .filter_map(|line| match (direction, line.kind) {
            (ReviewPatchDirection::RevertDiscarded, DiffLineKind::Context | DiffLineKind::Removed)
            | (ReviewPatchDirection::ApplyAccepted, DiffLineKind::Context | DiffLineKind::Added) => {
                Some(line.text.clone())
            }
            _ => None,
        })
        .collect()
}

fn diff_is_pure_addition(diff: &FileDiff) -> bool {
    diff.hunks.iter().any(|hunk| !hunk.lines.is_empty())
        && diff
            .hunks
            .iter()
            .flat_map(|hunk| hunk.lines.iter())
            .all(|line| line.kind == DiffLineKind::Added)
}

struct TextImage {
    lines: Vec<String>,
    trailing_newline: bool,
    line_ending: &'static str,
}

impl TextImage {
    fn parse(text: &str) -> Self {
        Self {
            lines: text.lines().map(ToString::to_string).collect(),
            trailing_newline: text.ends_with('\n'),
            line_ending: if text.contains("\r\n") { "\r\n" } else { "\n" },
        }
    }

    fn render(self) -> String {
        let mut rendered = self.lines.join(self.line_ending);
        if self.trailing_newline && !rendered.is_empty() {
            rendered.push_str(self.line_ending);
        }
        rendered
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn preview(path: &str, unified_diff: &str) -> DiffPreview {
        burin_tui_render::diff_preview_for_tool_input(
            "edit",
            &serde_json::json!({ "path": path, "unified_diff": unified_diff }),
            |_| None,
        )
        .expect("diff preview")
    }

    const TWO_HUNKS: &str = "@@ -1,2 +1,2 @@\n-a\n+b\n context\n@@ -9,1 +9,1 @@\n-x\n+y";

    #[test]
    fn commit_candidate_stages_file_with_parsed_hunk_count() {
        let mut pane = ReviewPane::default();
        pane.record_candidate("call-1", preview("src/lib.rs", TWO_HUNKS));
        assert_eq!(pane.staged_file_count(), 0, "pending only until terminal");
        assert!(pane.commit_candidate("call-1"));
        assert_eq!(pane.staged_file_count(), 1);
        assert_eq!(pane.store.file("src/lib.rs").unwrap().hunk_count, 2);
        assert_eq!(pane.diffs.len(), 1);
        assert_eq!(pane.diffs[0].hunks.len(), 2);
    }

    #[test]
    fn drop_candidate_discards_failed_edits() {
        let mut pane = ReviewPane::default();
        pane.record_candidate("call-1", preview("src/lib.rs", TWO_HUNKS));
        pane.drop_candidate("call-1");
        assert!(!pane.commit_candidate("call-1"));
        assert_eq!(pane.staged_file_count(), 0);
    }

    #[test]
    fn re_editing_a_path_replaces_its_diff() {
        let mut pane = ReviewPane::default();
        pane.record_candidate("call-1", preview("a.rs", TWO_HUNKS));
        pane.commit_candidate("call-1");
        pane.toggle_focused_hunk();
        assert!(pane.has_pending_discards());
        pane.record_candidate("call-2", preview("a.rs", "@@ -1,1 +1,1 @@\n-a\n+b"));
        pane.commit_candidate("call-2");
        assert_eq!(pane.staged_file_count(), 1);
        assert_eq!(pane.diffs.len(), 1);
        assert_eq!(pane.diffs[0].hunks.len(), 1);
        assert!(!pane.has_pending_discards(), "restage resets discard flags");
    }

    #[test]
    fn navigation_clamps_and_toggles() {
        let mut pane = ReviewPane::default();
        pane.record_candidate("c1", preview("a.rs", TWO_HUNKS));
        pane.commit_candidate("c1");
        pane.record_candidate("c2", preview("b.rs", "@@ -1,1 +1,1 @@\n-1\n+2"));
        pane.commit_candidate("c2");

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
    fn toggle_structural_flips_the_view_flag() {
        let mut pane = ReviewPane::default();
        assert!(
            !pane.view.structural,
            "structural overlay is off by default"
        );
        assert!(pane.toggle_structural());
        assert!(pane.view.structural);
        assert!(!pane.toggle_structural());
        assert!(!pane.view.structural);
    }

    #[test]
    fn clear_turn_resets_everything() {
        let mut pane = ReviewPane::default();
        pane.record_candidate("c1", preview("a.rs", TWO_HUNKS));
        pane.commit_candidate("c1");
        pane.record_candidate("c2", preview("pending.rs", TWO_HUNKS));
        pane.set_changeset(ReviewChangeset {
            schema: "harn.review_changeset.v1".to_string(),
            status: "ok".to_string(),
            changes: Vec::new(),
            candidate_callers: Vec::new(),
            counts: Default::default(),
        });
        pane.clear_turn();
        assert_eq!(pane.staged_file_count(), 0);
        assert!(pane.diffs.is_empty());
        assert!(pane.changeset().is_none());
        assert!(!pane.commit_candidate("c2"), "pending cleared too");
    }

    #[test]
    fn staged_plan_splits_accepted_discarded_and_partial_files() {
        let mut pane = ReviewPane::default();
        pane.record_candidate("c1", preview("accepted.rs", TWO_HUNKS));
        pane.commit_candidate("c1");
        pane.record_candidate("c2", preview("partial.rs", TWO_HUNKS));
        pane.commit_candidate("c2");
        pane.record_candidate("c3", preview("discarded.rs", TWO_HUNKS));
        pane.commit_candidate("c3");
        pane.store.toggle_hunk("partial.rs", 1);
        pane.store.discard_file("discarded.rs");

        let plan = pane.staged_apply_plan();
        assert_eq!(plan.commit_paths, vec!["accepted.rs"]);
        assert_eq!(plan.discard_paths, vec!["discarded.rs", "partial.rs"]);
        assert_eq!(plan.patch_paths, vec!["partial.rs"]);
    }

    #[test]
    fn live_plan_groups_whole_file_restores_by_tool_call() {
        let mut pane = ReviewPane::default();
        pane.record_candidate("edit-1", preview("a.rs", TWO_HUNKS));
        pane.commit_candidate("edit-1");
        pane.record_candidate("edit-2", preview("b.rs", TWO_HUNKS));
        pane.commit_candidate("edit-2");
        pane.store.discard_file("a.rs");
        pane.store.toggle_hunk("b.rs", 0);

        let plan = pane.live_apply_plan();
        assert_eq!(
            plan.restore_paths_by_tool_call.get("edit-1").cloned(),
            Some(vec!["a.rs".to_string()])
        );
        assert_eq!(plan.patch_paths, vec!["b.rs"]);
    }

    #[test]
    fn patch_reverts_selected_live_hunk() {
        let mut pane = ReviewPane::default();
        pane.record_candidate("call-1", preview("a.rs", TWO_HUNKS));
        pane.commit_candidate("call-1");
        pane.store.toggle_hunk("a.rs", 1);

        let edit = pane
            .patch_for_path(
                "a.rs",
                Some("b\ncontext\n3\n4\n5\n6\n7\n8\ny\n"),
                ReviewPatchDirection::RevertDiscarded,
            )
            .expect("patch");
        assert_eq!(edit.content, "b\ncontext\n3\n4\n5\n6\n7\n8\nx\n");
        assert!(!edit.delete_file);
    }

    #[test]
    fn patch_applies_only_accepted_staged_hunks() {
        let mut pane = ReviewPane::default();
        pane.record_candidate("call-1", preview("a.rs", TWO_HUNKS));
        pane.commit_candidate("call-1");
        pane.store.toggle_hunk("a.rs", 1);

        let edit = pane
            .patch_for_path(
                "a.rs",
                Some("a\ncontext\nx\n"),
                ReviewPatchDirection::ApplyAccepted,
            )
            .expect("patch");
        assert_eq!(edit.content, "b\ncontext\nx\n");
    }

    #[test]
    fn patch_rejects_drifted_content() {
        let mut pane = ReviewPane::default();
        pane.record_candidate("call-1", preview("a.rs", TWO_HUNKS));
        pane.commit_candidate("call-1");
        pane.store.toggle_hunk("a.rs", 0);

        let error = pane
            .patch_for_path(
                "a.rs",
                Some("someone else changed it\ncontext\nx\n"),
                ReviewPatchDirection::RevertDiscarded,
            )
            .expect_err("drift rejected");
        assert!(error.contains("current file no longer matches"));
    }

    #[test]
    fn reverting_a_fully_discarded_added_file_deletes_it() {
        let mut pane = ReviewPane::default();
        pane.record_candidate(
            "call-1",
            preview(
                "new.rs",
                "--- /dev/null\n+++ b/new.rs\n@@ -0,0 +1,2 @@\n+one\n+two",
            ),
        );
        pane.commit_candidate("call-1");
        pane.store.discard_file("new.rs");

        let edit = pane
            .patch_for_path(
                "new.rs",
                Some("one\ntwo"),
                ReviewPatchDirection::RevertDiscarded,
            )
            .expect("patch");
        assert!(edit.delete_file);
    }
}
