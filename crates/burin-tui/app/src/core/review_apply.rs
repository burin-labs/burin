use burin_tui_engine::AcpClientTransport;
use burin_tui_protocol::{
    method, session_fs_commit_staged_params, session_fs_discard_staged_params,
};

use super::overlay_data::left_alone_sentence;
use super::{App, FsApplyMode};

/// Enter in the open review. An error returned from an action ends the app, and
/// a refusal is an answer about one file, so the review stays open with its marks.
pub(super) fn apply_open_review(app: &mut App, transport: &dyn AcpClientTransport) {
    let mode = app.fs_apply_mode;
    match apply_review_decisions(app, transport, mode) {
        Ok(notice) => app.set_ui_notice(Some(notice)),
        Err(refusal) => app.set_ui_notice_sticky(Some(refusal)),
    }
}

impl App {
    /// Show what the agent changed on disk since the last look.
    pub(super) fn show_changed_files(&mut self) {
        if let Some(files) = self
            .host_session_controls
            .reviewed_files(&mut self.overlay_data.review.seen_version)
        {
            self.overlay_data.review.set_files(files);
            if self.ui.overlay() == burin_tui_state::Overlay::Review {
                self.overlay_data.review.show();
            }
        }
    }

    pub(super) fn show_stopped_edits(&mut self) {
        self.host_session_controls.finish_stopped_edits();
        self.show_changed_files();
    }

    pub(crate) fn clear_review(&mut self) {
        self.host_session_controls.forget_reviewed_files(&[]);
        self.overlay_data.review.clear_turn();
    }
}

/// Take the marked changes back. An error names every file that was left alone;
/// those stay listed with their marks.
pub(crate) fn apply_review_decisions(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    mode: FsApplyMode,
) -> Result<String, String> {
    if app.turn_in_flight() {
        return Err(burin_tui_util::localization::translate(
            "Wait for the active turn to finish before applying review decisions.",
        )
        .to_string());
    }
    let reviewed = app.overlay_data.review.staged_file_count();
    if reviewed == 0 {
        return Err(burin_tui_util::localization::translate(
            "No agent edits are staged for review this turn.",
        )
        .to_string());
    }
    app.overlay_data.review.show();
    if mode == FsApplyMode::Staged {
        settle_staged_writes(app, transport)?;
    }

    let (mut taken_back, mut refused, mut sentences) = (Vec::new(), Vec::new(), Vec::new());
    for (file, part) in app.overlay_data.review.taken_back() {
        match file.put_back(part.as_deref()) {
            Ok(()) => taken_back.push(file.path),
            Err(why) => {
                sentences.push(left_alone_sentence(&file.path, &why));
                refused.push(file.path);
            }
        }
    }
    if !taken_back.is_empty() {
        sentences.push(burin_tui_util::localized_format!(
            "Taken back: {paths}",
            paths = taken_back.join(", ")
        ));
    }
    if !refused.is_empty() {
        app.host_session_controls.forget_reviewed_files(&refused);
        app.show_changed_files();
        return Err(sentences.join(" "));
    }
    app.clear_review();
    app.close_overlay();
    Ok(sentences.pop().unwrap_or_else(|| {
        let paths = if reviewed == 1 { "path" } else { "paths" };
        burin_tui_util::localized_format!(
            "Accepted {}; no disk changes were needed.",
            format!("{reviewed} reviewed {paths}")
        )
    }))
}

/// Tell Harn which of its held-back writes to keep and which to drop.
fn settle_staged_writes(app: &App, transport: &dyn AcpClientTransport) -> Result<(), String> {
    let session_id = app
        .session_id
        .as_deref()
        .ok_or_else(|| "No active session yet — engine still starting.".to_string())?;
    let paths = |dropped: bool| -> Vec<String> {
        app.overlay_data
            .review
            .store
            .iter()
            .filter(|file| file.has_discards() == dropped)
            .map(|file| file.path.clone())
            .collect()
    };
    let (commit, discard) = (paths(false), paths(true));
    for (empty, method, params, label) in [
        (
            commit.is_empty(),
            method::SESSION_FS_COMMIT_STAGED,
            session_fs_commit_staged_params(session_id, &commit),
            "commit Harn staged writes",
        ),
        (
            discard.is_empty(),
            method::SESSION_FS_DISCARD_STAGED,
            session_fs_discard_staged_params(session_id, &discard),
            "discard Harn staged writes",
        ),
    ] {
        if !empty {
            transport.request(method, params).map_err(|error| {
                burin_tui_util::localized_format!(
                    "failed to {label}: {error}",
                    error = error,
                    label = label
                )
            })?;
        }
    }
    Ok(())
}
