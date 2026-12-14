//! Interactive checkpoint consent; Git effects stay in the shared owner.

use burin_tui_commands::CommandResult;
use burin_tui_util::{git_checkpoint, session_config};

use super::review::{format_checkpoint_list, format_revert_outcome, format_revert_preview};
use crate::core::App;

/// Ephemeral consent is bound to the workspace and the exact preview shown.
pub(crate) struct PendingRevert {
    project_root: String,
    plan: git_checkpoint::RevertPlan,
}

pub(super) fn run(app: &mut App, args: &[String]) -> CommandResult {
    let action = args.first().map(String::as_str).unwrap_or("status");
    match action {
        "status" | "inspect" | "show" => {
            let storage =
                git_checkpoint::list_checkpoints_if_git(&app.project_root).map_err(|message| {
                    burin_tui_util::localized_format!(
                        "Could not inspect Git checkpoints: {message}",
                        message = message
                    )
                })?;
            let mut status = session_config::git_checkpoint_status(&session_config::load());
            if let Some(listed) = storage {
                status.push_str(&burin_tui_util::localized_format!(
                    " {} retained checkpoint(s) use {} on disk.",
                    listed.checkpoints.len(),
                    git_checkpoint::format_disk_usage(listed.disk_usage_bytes)
                ));
            } else {
                status.push_str(burin_tui_util::localization::translate(
                    " This workspace is not a Git worktree.",
                ));
            }
            Ok(Some(status))
        }
        "on" | "enable" | "off" | "disable" => {
            let enabled = matches!(action, "on" | "enable");
            let mutation = session_config::set_git_checkpoint_enabled(enabled)?;
            Ok(Some(burin_tui_util::localized_format!(
                "{} Saved to {}.",
                session_config::git_checkpoint_status(&mutation.config),
                mutation.path.display()
            )))
        }
        "create" => {
            let checkpoint = git_checkpoint::create_checkpoint(&app.project_root, "tui-manual")
                .map_err(|message| {
                    burin_tui_util::localized_format!(
                        "Could not create Git checkpoint: {message}",
                        message = message
                    )
                })?;
            Ok(Some(burin_tui_util::localized_format!(
                "Git checkpoint {} created. Revert with /checkpoint revert {}.",
                checkpoint.id,
                checkpoint.id
            )))
        }
        "list" => {
            let listed =
                git_checkpoint::list_checkpoints(&app.project_root).map_err(|message| {
                    burin_tui_util::localized_format!(
                        "Could not list Git checkpoints: {message}",
                        message = message
                    )
                })?;
            Ok(Some(format_checkpoint_list(&listed)))
        }
        "revert" | "restore" => {
            let id = args.get(1).map(String::as_str).ok_or_else(|| {
                burin_tui_util::localization::translate("Usage: /checkpoint revert <id> [confirm]")
                    .to_string()
            })?;
            if args.len() == 3 && args.get(2).is_some_and(|word| word == "confirm") {
                let pending = app
                    .pending_checkpoint_revert
                    .take()
                    .filter(|pending| {
                        pending.project_root == app.project_root && pending.plan.checkpoint.id == id
                    })
                    .ok_or_else(|| {
                        burin_tui_util::localized_format!(
                            "Preview checkpoint {id} again before confirming it.",
                            id = id
                        )
                    })?;
                // apply_revert rechecks the retained preview under the Git lock.
                // Recomputing here would authorize edits the person never saw.
                let restored = git_checkpoint::apply_revert(&pending.plan).map_err(|message| {
                    burin_tui_util::localized_format!(
                        "Could not restore Git checkpoint: {message}",
                        message = message
                    )
                })?;
                return Ok(Some(format_revert_outcome(&restored)));
            }
            app.pending_checkpoint_revert = None;
            let plan = git_checkpoint::plan_revert(&app.project_root, id).map_err(|message| {
                burin_tui_util::localized_format!(
                    "Could not read Git checkpoint: {message}",
                    message = message
                )
            })?;
            let notice = format_revert_preview(&plan);
            app.pending_checkpoint_revert = Some(PendingRevert {
                project_root: app.project_root.clone(),
                plan,
            });
            Ok(Some(notice))
        }
        _ => Err(burin_tui_util::localization::translate(
            "Usage: /checkpoint [status|on|off|create|list|revert <id> [confirm]]",
        )
        .to_string()),
    }
}
