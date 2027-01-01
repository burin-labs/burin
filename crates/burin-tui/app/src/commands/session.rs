//! `/session`, `/image`, `/program`, and the goal + collaborative-plan commands.
//!
//! Split out of the former 2975-line `commands/mod.rs`; dispatch still
//! enters through [`super::AppCommandContext`].

use burin_tui_commands::CommandResult;
use burin_tui_state::AgentMode;
use burin_tui_util::{harn_driver, session_commands};
use serde_json::{json, Map, Value};

use crate::core::{BackgroundUpdate, PendingCommandResponse, PlanMutationResponse};

use super::services::{harn_command_notice, run_session_command, strip_usage_sentinel};

use super::*;

const GOAL_USAGE: &str = "Usage: /goal [set <text> [--verify <cmd>] | show | clear]";

fn session_goal_usage_error(args: &[String]) -> Option<&'static str> {
    let action = args.first().map(|arg| arg.trim().to_ascii_lowercase())?;
    if action.is_empty() {
        return None;
    }
    if matches!(action.as_str(), "show" | "status" | "clear" | "unset") {
        return None;
    }
    if action != "set" {
        return Some(burin_tui_util::localization::translate(GOAL_USAGE));
    }
    session_goal_set_objective(args)
        .is_none()
        .then_some(burin_tui_util::localization::translate(GOAL_USAGE))
}

/// The objective of a well-formed `/goal set`, without its `--verify` command.
pub(super) fn session_goal_set_objective(args: &[String]) -> Option<String> {
    let (action, rest) = args.split_first()?;
    if !action.trim().eq_ignore_ascii_case("set") {
        return None;
    }
    let objective = rest
        .iter()
        .take_while(|arg| *arg != "--verify" && !arg.starts_with("--verify="))
        .map(String::as_str)
        .collect::<Vec<_>>()
        .join(" ");
    let objective = objective.trim();
    (!objective.is_empty()).then(|| objective.to_string())
}

impl AppCommandContext<'_> {
    pub(super) fn session_action(&mut self, args: &[String]) -> CommandResult {
        let action = args.first().map(String::as_str).unwrap_or("list");
        match action {
            "resume" | "load" | "continue" => {
                let Some(target) = args.get(1).map(String::as_str) else {
                    return Err(burin_tui_util::localization::translate(
                        "Usage: /session resume <session-id-or-prefix>",
                    )
                    .to_string());
                };
                let entry =
                    session_commands::resolve_session_target(&self.app.project_root, target)
                        .map_err(|error| strip_usage_sentinel(&error.to_string()))?;
                let label = session_commands::session_display_label(&entry);
                self.app
                    .request_session_load(self.transport, &entry.id, &label)?;
                Ok(Some(
                    self.app
                        .ui
                        .notice()
                        .map(|notice| notice.text.clone())
                        .unwrap_or_else(|| {
                            burin_tui_util::localized_format!(
                                "Loading session {label}.",
                                label = label
                            )
                        }),
                ))
            }
            "delete" => self.delete_session_action(args),
            "inspect" | "show" | "status" => {
                let mut inspect_args = args.to_vec();
                if inspect_args.get(1).is_none() {
                    if let Some(session_id) = self.app.session_id.clone() {
                        inspect_args.push(session_id);
                    }
                }
                let mut text = match run_session_command(&self.app.project_root, &inspect_args) {
                    Ok(text) => text,
                    Err(error) if self.app.last_session_load_error.is_some() => error,
                    Err(error) => return Err(error),
                };
                if let Some(error) = self.app.last_session_load_error.as_deref() {
                    if !text.is_empty() {
                        text.push_str("\n\n");
                    }
                    text.push_str(burin_tui_util::localization::translate(
                        "Last load error:\n",
                    ));
                    text.push_str(error);
                }
                Ok(Some(text))
            }
            _ => Ok(Some(run_session_command(&self.app.project_root, args)?)),
        }
    }

    pub(super) fn rename_action(&mut self, args: &[String]) -> CommandResult {
        let Some(session_id) = self.app.session_id.clone() else {
            return Err(burin_tui_util::localization::translate(
                "There is no active session to rename yet.",
            )
            .to_string());
        };
        let title = args.join(" ");
        if title.trim().is_empty() {
            return Err(
                burin_tui_util::localization::translate("Usage: /rename <title>").to_string(),
            );
        }
        let title = burin_tui_util::session_commands::rename_session(
            &self.app.project_root,
            &session_id,
            &title,
        )
        .map_err(|error| strip_usage_sentinel(&error.to_string()))?;
        Ok(Some(burin_tui_util::localized_format!(
            "Renamed this session to \"{title}\".",
            title = title
        )))
    }

    fn delete_session_action(&mut self, args: &[String]) -> CommandResult {
        let Some(target) = args.get(1).map(String::as_str) else {
            return Err(burin_tui_util::localization::translate(
                "Usage: /session delete <session-id-or-prefix> [confirm]",
            )
            .to_string());
        };
        if args.len() > 3 {
            return Err(burin_tui_util::localization::translate(
                "Usage: /session delete <session-id-or-prefix> [confirm]",
            )
            .to_string());
        }
        let entry = session_commands::resolve_session_target(&self.app.project_root, target)
            .map_err(|error| strip_usage_sentinel(&error.to_string()))?;
        if self.app.session_id.as_deref() == Some(entry.id.as_str()) {
            return Err(burin_tui_util::localization::translate(
                "You cannot delete the active session. Start or switch sessions first.",
            )
            .to_string());
        }
        let label = session_commands::session_display_label(&entry);
        if args.get(2).map(String::as_str) != Some("confirm") {
            return Ok(Some(burin_tui_util::localized_format!("Delete {label}? This cannot be undone. Run `/session delete {} confirm` to continue.",
                entry.short_id, label = label)));
        }
        let deleted = session_commands::delete_session(&self.app.project_root, target)
            .map_err(|error| strip_usage_sentinel(&error.to_string()))?;
        Ok(Some(burin_tui_util::localized_format!(
            "Deleted session {}.",
            deleted.label
        )))
    }

    /// `/run <entry.harn> [prompt...]` — run a chosen Harn program in the
    /// in-process engine, surfacing its tool-call approvals through the modal.
    ///
    /// Generic by construction: the entrypoint is whatever path the user names;
    /// there are no skill/persona/release branches here. The run happens on a
    /// dedicated worker thread (its own engine + tokio runtime) so the frame
    /// loop keeps painting and `session/request_permission` requests park on the
    /// existing modal via [`BackgroundUpdate::ApprovalRequested`].
    /// `/image <path>` — attach an image file from disk to the next prompt
    /// (#3219). The attach helper resolves the path, sniffs the media type,
    /// base64-encodes the bytes and sets its own status notice — so we return
    /// `Ok(None)` and let that notice stand. `/image remove` drops them again.
    pub(super) fn image_action(&mut self, args: &[String]) -> CommandResult {
        if args.is_empty() {
            return Err(burin_tui_util::localization::translate(
                "Usage: /image <path-to-image-file>",
            )
            .to_string());
        }
        let path = args.join(" ");
        if path == "remove" {
            self.app.composer.clear_images();
            return Ok(Some(
                burin_tui_util::localization::translate("Removed the attached images.").to_string(),
            ));
        }
        self.app
            .refresh_selected_model_image_support(self.transport);
        crate::core::attach_image_file(self.app, self.transport, &path);
        Ok(None)
    }

    pub(super) fn run_program_action(&mut self, args: &[String]) -> CommandResult {
        let Some(entry) = args.first() else {
            return Err(burin_tui_util::localization::translate(
                "Usage: /run <entry.harn> [prompt...]",
            )
            .to_string());
        };
        let entry = std::path::PathBuf::from(entry);
        let prompt = args[1..].join(" ");
        let project_root = self.app.project_root.clone();
        let selection = self.app.host_session_controls.selected_model();
        let background = self.app.background_sender();
        let entry_label = entry.display().to_string();
        let worker_label = entry_label.clone();

        std::thread::Builder::new()
            .name("burin-run-program".to_string())
            .spawn(move || {
                let runtime = match tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                {
                    Ok(runtime) => runtime,
                    Err(error) => {
                        let _ = background.send(BackgroundUpdate::Notice(
                            burin_tui_util::localized_format!(
                                "/run failed to start a runtime: {error}",
                                error = error
                            ),
                        ));
                        return;
                    }
                };
                let responder = burin_tui_host::BurinHostResponder::new(project_root.clone());
                responder.session_controls().set_selected_model_policy(
                    selection.provider,
                    selection.model,
                    selection.context_window,
                    Some(&selection.tool_format),
                    Some(&selection.reasoning_effort),
                );
                let approval_background = background.clone();
                // Modal-backed approval handler: park each request on the UI and
                // block this worker until the user chooses.
                let mut approval = move |request: &burin_tui_render::ApprovalRequest| {
                    let (reply_tx, reply_rx) = std::sync::mpsc::channel();
                    if approval_background
                        .send(BackgroundUpdate::ApprovalRequested {
                            request: Box::new(request.clone()),
                            reply: reply_tx,
                        })
                        .is_err()
                    {
                        return run_program::ProgramApprovalDecision::Cancelled;
                    }
                    // The frame loop owns the sender side until it answers; a
                    // closed channel (loop gone) denies safely.
                    reply_rx
                        .recv()
                        .unwrap_or(run_program::ProgramApprovalDecision::Cancelled)
                };
                let login_background = background.clone();
                let on_github_login_used = move || {
                    let _ = login_background.send(BackgroundUpdate::Notice(
                        burin_tui_util::localization::translate("GitHub access used your gh login")
                            .to_string(),
                    ));
                };
                let outcome = runtime.block_on(run_program::run_program(
                    &entry,
                    &prompt,
                    &project_root,
                    &responder,
                    &mut approval,
                    &on_github_login_used,
                    &run_program::RunProgramConfig::default(),
                ));
                let message = match outcome {
                    Ok(outcome) => burin_tui_util::localized_format!(
                        "/run {worker_label} finished ({}; {}/{} tool calls approved).",
                        outcome
                            .stop_reason
                            .unwrap_or_else(|| "completed".to_string()),
                        outcome.approvals_granted,
                        outcome.approvals_requested,
                        worker_label = worker_label
                    ),
                    Err(error) => {
                        burin_tui_util::localized_format!(
                            "/run {worker_label} failed: {}",
                            strip_usage_sentinel(&error.to_string()),
                            worker_label = worker_label
                        )
                    }
                };
                let _ = background.send(BackgroundUpdate::Notice(message));
            })
            .map_err(|error| {
                burin_tui_util::localized_format!(
                    "failed to start run-program worker: {error}",
                    error = error
                )
            })?;

        Ok(Some(burin_tui_util::localized_format!("Running {entry_label} in the in-process engine. Tool-call approvals will appear when requested.", entry_label = entry_label)))
    }

    pub(super) fn run_harn_pipeline_command(
        &mut self,
        subcommand: &str,
        args: &[String],
        force_json: bool,
        extra: &Map<String, Value>,
    ) -> CommandResult {
        let result =
            harn_driver::run_pipeline(&self.app.project_root, subcommand, args, force_json, extra)
                .map_err(|error| strip_usage_sentinel(&error.to_string()))?;
        Ok(Some(harn_command_notice(&result)))
    }

    /// Run a reviewed product command whose contract includes a project-local
    /// mutation. Callers opt in at the dispatch site instead of granting every
    /// delegated slash command write authority.
    pub(super) fn run_harn_pipeline_command_with_project_write(
        &mut self,
        subcommand: &str,
        args: &[String],
        force_json: bool,
        extra: &Map<String, Value>,
    ) -> CommandResult {
        let result = harn_driver::run_pipeline_with_project_write(
            &self.app.project_root,
            subcommand,
            args,
            force_json,
            extra,
        )
        .map_err(|error| strip_usage_sentinel(&error.to_string()))?;
        Ok(Some(harn_command_notice(&result)))
    }

    pub(super) fn session_goal_pipeline_extra(&self) -> Map<String, Value> {
        let mut extra = Map::new();
        if let Some(session_id) = self.app.session_id.as_deref() {
            extra.insert("session_goal_id".to_string(), json!(session_id));
        }
        extra.insert("source".to_string(), json!("tui"));
        extra
    }

    pub(super) fn run_session_goal_command(&mut self, args: &[String]) -> CommandResult {
        if self.app.session_goal_clear_pending_or_failed() {
            return Err(
                "Finishing the conversation reset. If it failed, retry /clear first.".into(),
            );
        }
        if self.app.session_id.is_none() {
            return Ok(Some(
                burin_tui_util::localization::translate("No active session for /goal.").to_string(),
            ));
        }
        if let Some(usage) = session_goal_usage_error(args) {
            return Ok(Some(usage.to_string()));
        }
        let extra = self.session_goal_pipeline_extra();
        self.run_harn_pipeline_command("session-goal", args, false, &extra)
    }

    pub(super) fn collaborative_plan_action(&mut self, args: &[String]) -> CommandResult {
        let title = args
            .iter()
            .filter(|arg| !matches!(arg.as_str(), "--review" | "--broad" | "--shovel-ready"))
            .cloned()
            .collect::<Vec<_>>()
            .join(" ")
            .trim()
            .to_string();
        if title.is_empty() {
            if self.app.plan_workspace.is_some() {
                self.app
                    .open_overlay(burin_tui_state::Overlay::PlanWorkspace);
                return Ok(Some(
                    burin_tui_util::localization::translate(
                        "Opened the current canonical collaborative plan workspace.",
                    )
                    .to_string(),
                ));
            }
            return Ok(Some(
                burin_tui_util::localization::translate("Usage: /plan <task title>").to_string(),
            ));
        }
        let session_id = self.app.session_id.clone().ok_or_else(|| {
            burin_tui_util::localization::translate(
                "No active session yet — engine still starting.",
            )
            .to_string()
        })?;
        self.transport
            .request(
                burin_tui_protocol::method::SESSION_SET_MODE,
                burin_tui_protocol::session_set_mode_params(&session_id, "plan"),
            )
            .map_err(|error| {
                burin_tui_util::localized_format!(
                    "failed to switch Harn session to plan mode: {error}",
                    error = error
                )
            })?;
        self.app.runtime.set_mode(AgentMode::Plan);
        let prompt = format!(
            "Create a collaborative implementation plan for: {title}. Use emit_plan/update_plan so Harn emits the canonical revisioned plan document. Include concrete verification commands and end after the plan is ready for review; do not execute it."
        );
        self.app
            .submit_text(self.transport, &prompt)
            .map_err(|error| {
                burin_tui_util::localized_format!(
                    "failed to request collaborative plan: {error}",
                    error = error
                )
            })?;
        Ok(Some(
            burin_tui_util::localization::translate("Creating a canonical collaborative plan; the workspace will open when Harn emits it.")
                .to_string(),
        ))
    }

    pub(super) fn apply_canonical_plan(&mut self) -> CommandResult {
        let Some(session_id) = self.app.session_id.clone() else {
            return Err(burin_tui_util::localization::translate(
                "No active session yet — engine still starting.",
            )
            .to_string());
        };
        let Some(workspace) = self.app.plan_workspace.as_ref() else {
            return Ok(Some(
                burin_tui_util::localization::translate(
                    "No canonical plan document to apply. Run /plan first.",
                )
                .to_string(),
            ));
        };
        if self.app.turn_in_flight() {
            return Ok(Some(
                burin_tui_util::localization::translate(
                    "Wait for the active turn before approving a plan revision.",
                )
                .to_string(),
            ));
        }
        if workspace.dirty {
            return Ok(Some(
                burin_tui_util::localization::translate(
                    "The plan has unsaved edits. Press Ctrl+S in the plan workspace before /apply.",
                )
                .to_string(),
            ));
        }
        let document_id = workspace.document.document_id.clone();
        let revision_id = workspace.document.current_revision.revision_id.clone();
        let request_id = self
            .transport
            .request(
                burin_tui_protocol::method::SESSION_PLAN_DOCUMENT_MUTATE,
                burin_tui_protocol::plan_document_mutation_params(
                    &session_id,
                    &document_id,
                    &revision_id,
                    json!({"kind": "approve", "reviewer": "user"}),
                ),
            )
            .map_err(|error| {
                burin_tui_util::localized_format!(
                    "failed to approve canonical plan revision: {error}",
                    error = error
                )
            })?;
        self.app.track_command_response(
            request_id,
            PendingCommandResponse::PlanMutation {
                action: PlanMutationResponse::ApproveAndExecute,
                session_id,
                document_id: document_id.clone(),
                expected_revision_id: revision_id.clone(),
            },
        );
        Ok(Some(burin_tui_util::localized_format!(
            "Approving plan {document_id} at canonical revision {revision_id}.",
            document_id = document_id,
            revision_id = revision_id
        )))
    }
}

#[cfg(test)]
mod tests {
    use super::session_goal_usage_error;

    fn args(values: &[&str]) -> Vec<String> {
        values.iter().map(|value| (*value).to_string()).collect()
    }

    #[test]
    fn goal_usage_errors_are_rejected_without_starting_harn() {
        assert!(session_goal_usage_error(&args(&["bogus"])).is_some());
        assert!(session_goal_usage_error(&args(&["set"])).is_some());
        assert!(session_goal_usage_error(&args(&["set", "--verify", "cargo", "test"])).is_some());
        assert!(session_goal_usage_error(&args(&["set", " ", "--verify=swift test"])).is_some());
    }

    #[test]
    fn valid_goal_commands_continue_to_the_pipeline_owner() {
        for values in [
            &[][..],
            &[" "][..],
            &["show"][..],
            &["status"][..],
            &["clear"][..],
            &["unset"][..],
            &["set", "ship", "the", "fix"][..],
            &["set", "ship", "--verify", "cargo", "test"][..],
        ] {
            assert_eq!(session_goal_usage_error(&args(values)), None, "{values:?}");
        }
    }
}
