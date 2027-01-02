use std::fs;
use std::io::ErrorKind;
use std::path::{Component, Path, PathBuf};

use burin_tui_engine::AcpClientTransport;

use super::overlay_data::{ReviewContentEdit, ReviewPatchDirection};
use super::{App, FsApplyMode, PendingCommandResponse};

struct ReviewResolvedWrite {
    path: String,
    absolute_path: PathBuf,
    edit: ReviewContentEdit,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ReviewRestoreRequest {
    pub session_id: String,
    pub tool_call_id: String,
    pub paths: Vec<String>,
}

/// Enter in the open review. An error returned from an action ends the app, and
/// a refusal is an answer about one file, so the review stays open with its marks.
pub(super) fn apply_open_review(app: &mut App, transport: &dyn AcpClientTransport) {
    let mode = app.fs_apply_mode;
    match apply_review_decisions(app, transport, mode) {
        Ok(notice) => app.set_ui_notice(Some(notice)),
        Err(refusal) => app.set_ui_notice_sticky(Some(refusal)),
    }
}

pub(crate) fn apply_review_decisions(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    mode: FsApplyMode,
) -> Result<String, String> {
    if app.pending_command_responses.values().any(|pending| {
        matches!(pending, PendingCommandResponse::ReviewRestore(request)
            if app.session_id.as_deref() == Some(request.session_id.as_str()))
    }) {
        return Ok(burin_tui_util::localization::translate(
            "The reviewed files are still being restored. Wait for the result before applying again.",
        ).to_string());
    }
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
    let session_id = app
        .session_id
        .clone()
        .ok_or_else(|| "No active session yet — engine still starting.".to_string())?;

    let (notice, pending_paths) = match mode {
        FsApplyMode::Staged => (
            apply_staged_review(app, transport, &session_id, reviewed)?,
            Vec::new(),
        ),
        FsApplyMode::Live => apply_live_review(app, transport, &session_id, reviewed)?,
    };
    if pending_paths.is_empty() {
        app.overlay_data.review.clear_turn();
    } else {
        app.overlay_data.review.retain_paths(&pending_paths);
    }
    app.close_overlay();
    Ok(notice)
}

fn apply_staged_review(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    session_id: &str,
    reviewed: usize,
) -> Result<String, String> {
    let plan = app.overlay_data.review.staged_apply_plan();
    validate_review_paths(app, &plan.commit_paths)?;
    validate_review_paths(app, &plan.discard_paths)?;
    let writes = review_writes(app, &plan.patch_paths, ReviewPatchDirection::ApplyAccepted)?;

    send_staged_request(
        transport,
        burin_tui_protocol::method::SESSION_FS_COMMIT_STAGED,
        session_id,
        &plan.commit_paths,
        "commit Harn staged writes",
    )?;
    send_staged_request(
        transport,
        burin_tui_protocol::method::SESSION_FS_DISCARD_STAGED,
        session_id,
        &plan.discard_paths,
        "discard Harn staged writes",
    )?;
    apply_writes(writes)?;

    Ok(review_notice(
        FsApplyMode::Staged,
        reviewed,
        plan.commit_paths.len(),
        plan.discard_paths.len(),
        0,
        plan.patch_paths.len(),
    ))
}

fn apply_live_review(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    session_id: &str,
    reviewed: usize,
) -> Result<(String, Vec<String>), String> {
    let plan = app.overlay_data.review.live_apply_plan();
    for paths in plan.restore_paths_by_tool_call.values() {
        validate_review_paths(app, paths)?;
    }
    let writes = review_writes(
        app,
        &plan.patch_paths,
        ReviewPatchDirection::RevertDiscarded,
    )?;

    let mut restored = 0usize;
    for (tool_call_id, paths) in &plan.restore_paths_by_tool_call {
        if paths.is_empty() {
            continue;
        }
        let request_id = transport
            .request(
                burin_tui_protocol::method::SESSION_RESTORE_TOOL_CALL,
                burin_tui_protocol::session_restore_tool_call_params(
                    session_id,
                    tool_call_id,
                    paths,
                ),
            )
            .map_err(|error| {
                burin_tui_util::localized_format!(
                    "failed to restore Harn tool call: {error}",
                    error = error
                )
            })?;
        app.track_command_response(
            request_id,
            PendingCommandResponse::ReviewRestore(ReviewRestoreRequest {
                session_id: session_id.to_string(),
                tool_call_id: tool_call_id.clone(),
                paths: paths.clone(),
            }),
        );
        restored += paths.len();
    }
    apply_writes(writes)?;

    let notice = review_notice(
        FsApplyMode::Live,
        reviewed,
        0,
        0,
        restored,
        plan.patch_paths.len(),
    );
    Ok((
        notice,
        plan.restore_paths_by_tool_call
            .into_values()
            .flatten()
            .collect(),
    ))
}

fn send_staged_request(
    transport: &dyn AcpClientTransport,
    method: &str,
    session_id: &str,
    paths: &[String],
    label: &str,
) -> Result<(), String> {
    if paths.is_empty() {
        return Ok(());
    }
    let params = match method {
        burin_tui_protocol::method::SESSION_FS_COMMIT_STAGED => {
            burin_tui_protocol::session_fs_commit_staged_params(session_id, paths)
        }
        burin_tui_protocol::method::SESSION_FS_DISCARD_STAGED => {
            burin_tui_protocol::session_fs_discard_staged_params(session_id, paths)
        }
        _ => {
            return Err(burin_tui_util::localized_format!(
                "Unsupported staged filesystem method {method}.",
                method = method
            ))
        }
    };
    transport.request(method, params).map_err(|error| {
        burin_tui_util::localized_format!(
            "failed to {label}: {error}",
            error = error,
            label = label
        )
    })?;
    Ok(())
}

fn review_writes(
    app: &App,
    paths: &[String],
    direction: ReviewPatchDirection,
) -> Result<Vec<ReviewResolvedWrite>, String> {
    paths
        .iter()
        .map(|path| {
            let absolute_path = resolve_review_workspace_path(&app.project_root, path)?;
            let current = match fs::read_to_string(&absolute_path) {
                Ok(content) => Some(content),
                Err(error) if error.kind() == ErrorKind::NotFound => None,
                Err(error) => {
                    return Err(burin_tui_util::localized_format!(
                        "Could not read reviewed file {}: {error}",
                        absolute_path.display(),
                        error = error
                    ));
                }
            };
            let edit =
                app.overlay_data
                    .review
                    .patch_for_path(path, current.as_deref(), direction)?;
            Ok(ReviewResolvedWrite {
                path: path.clone(),
                absolute_path,
                edit,
            })
        })
        .collect()
}

fn validate_review_paths(app: &App, paths: &[String]) -> Result<(), String> {
    for path in paths {
        resolve_review_workspace_path(&app.project_root, path)?;
    }
    Ok(())
}

fn apply_writes(writes: Vec<ReviewResolvedWrite>) -> Result<(), String> {
    for write in writes {
        if write.edit.delete_file {
            match fs::remove_file(&write.absolute_path) {
                Ok(()) => {}
                Err(error) if error.kind() == ErrorKind::NotFound => {}
                Err(error) => {
                    return Err(burin_tui_util::localized_format!(
                        "Could not delete reviewed file {}: {error}",
                        write.absolute_path.display(),
                        error = error
                    ));
                }
            }
            continue;
        }
        if let Some(parent) = write.absolute_path.parent() {
            fs::create_dir_all(parent).map_err(|error| {
                burin_tui_util::localized_format!(
                    "Could not create parent directory for reviewed file {}: {error}",
                    write.absolute_path.display(),
                    error = error
                )
            })?;
        }
        fs::write(&write.absolute_path, &write.edit.content).map_err(|error| {
            burin_tui_util::localized_format!(
                "Could not write reviewed file {} ({}): {error}",
                write.path,
                write.absolute_path.display(),
                error = error
            )
        })?;
    }
    Ok(())
}

fn resolve_review_workspace_path(
    project_root: &str,
    relative_path: &str,
) -> Result<PathBuf, String> {
    let raw = Path::new(relative_path);
    if raw.is_absolute() {
        return Err(burin_tui_util::localized_format!(
            "Review path {relative_path} must be workspace-relative.",
            relative_path = relative_path
        ));
    }
    let mut normalized = PathBuf::new();
    for component in raw.components() {
        match component {
            Component::Normal(part) => normalized.push(part),
            Component::CurDir => {}
            Component::ParentDir | Component::Prefix(_) | Component::RootDir => {
                return Err(burin_tui_util::localized_format!(
                    "Review path {relative_path} must stay inside the workspace.",
                    relative_path = relative_path
                ));
            }
        }
    }
    if normalized.as_os_str().is_empty() {
        return Err(
            burin_tui_util::localization::translate("Review path cannot be empty.").to_string(),
        );
    }

    let root = fs::canonicalize(project_root).map_err(|error| {
        burin_tui_util::localized_format!(
            "Could not resolve project root {project_root}: {error}",
            error = error,
            project_root = project_root
        )
    })?;
    let candidate = root.join(normalized);
    let guard = nearest_existing_ancestor(&candidate)
        .and_then(|path| fs::canonicalize(path).ok())
        .ok_or_else(|| {
            format!(
                "Could not resolve an existing ancestor for reviewed file {}.",
                candidate.display()
            )
        })?;
    if !guard.starts_with(&root) {
        return Err(burin_tui_util::localized_format!(
            "Review path {} resolves outside the workspace.",
            relative_path
        ));
    }
    Ok(candidate)
}

fn nearest_existing_ancestor(path: &Path) -> Option<&Path> {
    let mut cursor = Some(path);
    while let Some(path) = cursor {
        if path.exists() {
            return Some(path);
        }
        cursor = path.parent();
    }
    None
}

fn review_notice(
    mode: FsApplyMode,
    reviewed: usize,
    committed: usize,
    discarded: usize,
    restored: usize,
    patched: usize,
) -> String {
    let mut parts = Vec::new();
    if committed > 0 {
        parts.push(format!("requested commit of {}", path_count(committed)));
    }
    if discarded > 0 {
        parts.push(format!("requested discard of {}", path_count(discarded)));
    }
    if restored > 0 {
        parts.push(format!("requested restore of {}", path_count(restored)));
    }
    if patched > 0 {
        parts.push(format!("wrote {}", partial_count(patched)));
    }
    if parts.is_empty() {
        return burin_tui_util::localized_format!(
            "Accepted {}; no disk changes were needed.",
            path_count(reviewed)
        );
    }
    burin_tui_util::localized_format!(
        "Applied review decisions in {} mode: {}.",
        mode.label(),
        parts.join(", ")
    )
}

fn path_count(count: usize) -> String {
    format!("{count} reviewed path{}", if count == 1 { "" } else { "s" })
}

fn partial_count(count: usize) -> String {
    format!(
        "{count} partial reviewed path{}",
        if count == 1 { "" } else { "s" }
    )
}
