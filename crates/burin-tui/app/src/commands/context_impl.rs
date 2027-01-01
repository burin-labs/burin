//! The `CommandContext` trait implementation: the one surface the command
//! crate dispatches through.
//!
//! A trait impl must be a single block, so this stays whole. Its arms
//! delegate to the inherent methods in the sibling command modules.

use burin_tui_commands::{CommandContext, CommandResult, Overlay as CmdOverlay};
use burin_tui_permissions::permission_policy::standing_approval_rung;
use burin_tui_permissions::ActionArgs as PermissionActionArgs;
use burin_tui_state::{AgentMode, Overlay as UiOverlay};
use burin_tui_util::{
    agent_config, harn_driver, harnpack_import, local_agent_attach, session_config,
    workspace_anchor,
};
use serde_json::{Map, Value};

use crate::core::{
    apply_review_decisions, workspace_anchor_method, BackgroundUpdate, FsApplyMode,
    PendingCommandResponse, SettingsSection,
};

use super::context_report::run_context_command;
use super::services::{
    harn_command_notice, local_policy_notice, run_gui_handoff_command, run_inbox_command,
    run_llama_server_command, run_native_harn_command, run_ollama_command, run_portal_command,
    run_workflow_command, run_workflows_command, strip_usage_sentinel,
};
use super::util::{
    describe_limits, parse_approval_rung, parse_limit_args, run_notify_command, run_usage_command,
    tool_approval_set_notice, tool_approval_status_notice,
};

use super::review::*;
use super::util::budget_rearm_params;
use super::*;

impl CommandContext for AppCommandContext<'_> {
    // ---- Turn state -------------------------------------------------------

    fn turn_in_flight(&self) -> bool {
        self.app.turn_in_flight()
    }

    fn defer_conversation_command(&mut self, command: &str, args: &[String]) -> CommandResult {
        // A new goal redirects the running turn now, as a steer carrying the
        // objective. The session's run is held by that turn, so the saved goal
        // (with any `--verify`) is still written by the queued command.
        if command == "/goal"
            && self.app.is_turn_active()
            && !self.app.turn_waiting_for_checkpoint()
        {
            if let Some(objective) = super::session::session_goal_set_objective(args) {
                self.app
                    .submit_text_as_steer(self.transport, &objective, None, Some(&objective))
                    .map_err(|error| error.to_string())?;
            }
        }
        let replaced = self.app.queue_conversation_command(command, args);
        let message = match replaced {
            Some(previous) => {
                burin_tui_util::localized_format!(
                    "Queued {command} to run after this turn. Replaced queued {previous}.",
                    command = command,
                    previous = previous
                )
            }
            None => burin_tui_util::localized_format!(
                "Queued {command} to run after this turn.",
                command = command
            ),
        };
        Ok(Some(message))
    }

    // ---- Overlays ---------------------------------------------------------

    fn open_overlay(&mut self, overlay: CmdOverlay) -> CommandResult {
        let ui_overlay = Self::ui_overlay_for(overlay);
        self.app.open_overlay(ui_overlay);
        Ok(None)
    }

    // ---- Mode / theme -----------------------------------------------------

    fn set_mode(&mut self, mode: &str) -> CommandResult {
        if mode.trim().eq_ignore_ascii_case("plan") && self.app.plan_workspace.is_some() {
            self.app
                .open_overlay(burin_tui_state::Overlay::PlanWorkspace);
            return Ok(Some(
                burin_tui_util::localization::translate(
                    "Opened the current canonical collaborative plan workspace.",
                )
                .to_string(),
            ));
        }
        let parsed = match mode.trim().to_ascii_lowercase().as_str() {
            "agent" => AgentMode::Agent,
            "plan" => AgentMode::Plan,
            "ask" => AgentMode::Ask,
            "architect" => AgentMode::Architect,
            other => {
                return Err(burin_tui_util::localized_format!(
                    "Unknown mode '{other}'. Use agent | plan | ask | architect.",
                    other = other
                ));
            }
        };
        self.app.runtime.set_mode(parsed);
        Ok(Some(burin_tui_util::localized_format!(
            "Mode set to {mode}.",
            mode = mode
        )))
    }

    fn set_theme(&mut self, theme: &str) -> CommandResult {
        let normalized = theme.trim().to_ascii_lowercase();
        match normalized.as_str() {
            "auto" | "dark" | "light" => {
                self.app.theme = normalized.clone();
                Ok(Some(burin_tui_util::localized_format!(
                    "Theme set to {normalized}.",
                    normalized = normalized
                )))
            }
            other => Err(burin_tui_util::localized_format!(
                "Unknown theme '{other}'. Use auto | dark | light.",
                other = other
            )),
        }
    }

    fn set_language(&mut self, code: &str) -> CommandResult {
        let trimmed = code.trim();
        if trimmed.is_empty() || matches!(trimmed, "status" | "show" | "inspect") {
            return Ok(Some(session_config::conversation_language_status(
                &session_config::load(),
            )));
        }
        let mutation = session_config::set_conversation_language(trimmed)?;
        self.app
            .host_session_controls
            .set_user_language(mutation.config.language());
        let status = session_config::conversation_language_status(&mutation.config);
        Ok(Some(burin_tui_util::localized_format!(
            "{status} Saved to {}.",
            mutation.path.display(),
            status = status
        )))
    }

    fn set_tool_approval(&mut self, policy: &str) -> CommandResult {
        // `--session` means "this session only". Without it the choice is the
        // standing one, which is the ask in bc#8752: a person should pick a
        // rung once rather than re-select it every session.
        let mut session_only = false;
        let mut word: Option<&str> = None;
        for token in policy.split_whitespace() {
            match token {
                "--session" | "--once" => session_only = true,
                other => word = Some(other),
            }
        }
        let saved = session_config::load();
        let standing = standing_approval_rung(saved.standing_approval_rung_text()).0;
        let Some(word) = word.filter(|w| !matches!(*w, "help" | "status" | "?")) else {
            return Ok(Some(tool_approval_status_notice(
                self.app.approval_rung,
                standing,
            )));
        };
        let rung = parse_approval_rung(word)?;
        self.app.set_approval_rung(rung);
        if session_only {
            return Ok(Some(tool_approval_set_notice(rung, false)));
        }
        match session_config::set_standing_approval_rung(rung.name) {
            Ok(_) => Ok(Some(tool_approval_set_notice(rung, true))),
            // The rung is live either way; only the saving failed. Saying so
            // is the point: a person told the choice was saved, whose next
            // session starts somewhere else, has been lied to.
            Err(error) => Ok(Some(burin_tui_util::localized_format!(
                "{} Could not save it for new sessions: {error}",
                tool_approval_set_notice(rung, false),
                error = error
            ))),
        }
    }

    fn set_apply_mode(&mut self, mode: &str) -> CommandResult {
        let trimmed = mode.trim();
        if trimmed.is_empty() {
            return Err(burin_tui_util::localization::translate(
                "Usage: /apply-mode <live|staged>",
            )
            .to_string());
        };
        let Some(apply_mode) = FsApplyMode::parse(trimmed) else {
            return Err(burin_tui_util::localized_format!(
                "Unknown apply mode '{trimmed}'. Use live | staged.",
                trimmed = trimmed
            ));
        };
        let Some(session_id) = self.app.session_id.as_deref() else {
            return Err(burin_tui_util::localization::translate(
                "No active session yet — engine still starting.",
            )
            .to_string());
        };
        self.transport
            .request(
                burin_tui_protocol::method::SESSION_FS_MODE,
                burin_tui_protocol::session_fs_mode_params(session_id, apply_mode.harn_mode()),
            )
            .map_err(|error| {
                burin_tui_util::localized_format!(
                    "failed to set Harn filesystem mode: {error}",
                    error = error
                )
            })?;
        self.app.fs_apply_mode = apply_mode;
        Ok(Some(burin_tui_util::localized_format!("Requested filesystem apply mode: {}. Harn will report staged-write counts as they change.",
            apply_mode.label())))
    }

    fn checkpoint_action(&mut self, args: &[String]) -> CommandResult {
        super::checkpoint::run(self.app, args)
    }

    fn set_accessibility_mode(&mut self, mode: Option<&str>) -> CommandResult {
        accessibility::set_mode(self.app, mode)
    }

    fn set_mouse_capture(&mut self, mode: Option<&str>) -> CommandResult {
        mouse::set_capture(self.app, mode)
    }

    fn history_retention_action(&mut self, args: &[String]) -> CommandResult {
        history::run(self.app, args)
    }

    fn toggle(&mut self, flag: &str, state: Option<bool>) -> CommandResult {
        match flag {
            "verbose" => {
                let enabled = match state {
                    Some(enabled) => {
                        self.app.ui.set_verbose_tool_calls(enabled);
                        enabled
                    }
                    None => {
                        self.app.ui.toggle_verbose_tool_calls();
                        self.app.ui.verbose_tool_calls()
                    }
                };
                Ok(Some(burin_tui_util::localized_format!(
                    "Verbose tool-call rendering {}.",
                    util::enabled_word(enabled)
                )))
            }
            _ => self.not_wired("toggle", flag),
        }
    }

    // ---- ACP-method senders ----------------------------------------------

    fn fork_session(&mut self, beginning: bool, title: &str) -> CommandResult {
        self.app
            .request_canonical_fork(self.transport, beginning, title.to_string(), None)?;
        Ok(Some(
            burin_tui_util::localization::translate(
                "Reading acknowledged conversation history before forking.",
            )
            .to_string(),
        ))
    }

    fn send_acp(&mut self, method: &str, params: Value, notice: Option<&str>) -> CommandResult {
        match self.app.session_id.clone() {
            Some(session_id) => {
                // Thread the active session id into the params (the ACP session
                // methods all key on `sessionId`), without clobbering an
                // explicit one the handler already set.
                let mut params = params;
                if params.get("sessionId").is_none() {
                    if let Value::Object(map) = &mut params {
                        map.insert("sessionId".to_string(), Value::String(session_id));
                    }
                }
                self.transport.request(method, params).map_err(|e| {
                    burin_tui_util::localized_format!("Could not reach the engine: {e}", e = e)
                })?;
                // The wire method name is internal jargon and must never surface
                // as a timeline notice (bc#4839). Surface only the caller's
                // plain-language confirmation, or nothing for a silent send.
                Ok(notice.map(str::to_string))
            }
            None => Err(burin_tui_util::localization::translate(
                "No active session yet — engine still starting.",
            )
            .to_string()),
        }
    }

    // ---- Conversation control --------------------------------------------

    fn submit_prompt(&mut self, text: &str) -> CommandResult {
        // `/plan <task>` and similar route here; queue it through the same
        // submit path the composer uses so the single-in-flight + session
        // guards apply uniformly.
        self.app.submit_text(self.transport, text).map_err(|e| {
            burin_tui_util::localized_format!("failed to submit prompt: {e}", e = e)
        })?;
        Ok(None)
    }

    fn clear_conversation(&mut self) -> CommandResult {
        if self.app.refuse_while_rewinding() {
            return Err(crate::core::REWIND_IN_FLIGHT.to_string());
        }
        // Admission before effects: a refused clear leaves running work alone.
        if let Some(refusal) = self.app.session_reset_refusal() {
            return Err(refusal.into());
        }
        if self.app.session_reset_failed() {
            self.app.start_session_reset(self.transport)?;
            return Ok(Some("Retrying the conversation reset.".into()));
        }
        if self.app.session_goal_clear_failed() {
            // This is the recovery path named by the failure notice, not a
            // second request to discard messages queued during the reset.
            self.app.start_session_goal_clear();
            return Ok(Some("Retrying the conversation reset.".into()));
        }
        // Order-of-operations: stand down any in-flight work *before* wiping the
        // view, so a still-running turn can't keep streaming into the cleared
        // transcript and a tool blocked on approval never strands the engine.
        // (Covers the `/compact` → `/clear` and mid-stream-`/clear` races.)
        let outcome = self
            .app
            .interrupt_in_flight(self.transport)
            .map_err(|error| {
                burin_tui_util::localized_format!(
                    "failed to stand down the running turn: {error}",
                    error = error
                )
            })?;
        if !outcome.turn_was_active {
            self.app
                .stop_idle_background_commands(self.transport)
                .map_err(|error| {
                    format!(
                        "Could not stop background work before clearing the conversation: {error}"
                    )
                })?;
        }
        self.app.start_session_reset(self.transport)?;
        let discarded_prompts = self.app.discard_queued_prompts();
        self.app.start_session_goal_clear();
        self.app.reset_session_inputs();
        self.app.sync_session_inputs(self.transport).map_err(|_| {
            burin_tui_util::localization::translate(
                "Could not clear the inputs in the running harness. Retry with /secrets retry.",
            )
            .to_string()
        })?;
        self.app.timeline.clear();
        self.app.transcript_cache.clear();
        // Drop any follow-up chips: they reference the transcript we just wiped.
        self.app.clear_follow_up_suggestions();
        let discarded = self.app.discard_deferred_conversation_command();
        // A cleared conversation starts a fresh usage scope, so header totals
        // from the wiped turns must not linger.
        self.app.runtime.reset_usage();
        self.app.scroll = burin_tui_render::FOLLOW_TRANSCRIPT_TAIL;
        let mut notice = if outcome.interrupted {
            let prefix = stand_down_prefix(&outcome);
            burin_tui_util::localized_format!("{prefix} Cleared the conversation.", prefix = prefix)
        } else {
            burin_tui_util::localization::translate("Conversation cleared.").to_string()
        };
        if let Some(command) = discarded {
            notice.push_str(&burin_tui_util::localized_format!(
                " Discarded queued {command}.",
                command = command
            ));
        }
        if let Some(discarded) =
            crate::core::App::discarded_queued_prompts_notice(discarded_prompts)
        {
            notice.push_str(&discarded);
        }
        Ok(Some(notice))
    }

    fn cancel(&mut self) -> CommandResult {
        // A pending approval with no active turn (e.g. the spend stop card, or
        // a tool approval racing a just-finished turn) is still cancellable.
        if !self.app.turn_in_flight() && self.app.approval.is_none() {
            return Ok(Some(
                burin_tui_util::localization::translate("Nothing to cancel.").to_string(),
            ));
        }
        if self.app.pending_checkpoint_submission.is_some() && self.app.approval.is_none() {
            // Nothing has started, so this is Esc: the message is taken back.
            return crate::core::cancel_turn(self.app, self.transport)
                .map(|()| None)
                .map_err(|error| error.to_string());
        }
        // Single shared teardown: answer a pending approval, notify harn, and
        // finalize the turn locally + mark any half-rendered tool call cancelled.
        let outcome = self
            .app
            .interrupt_in_flight(self.transport)
            .map_err(|error| {
                burin_tui_util::localized_format!(
                    "failed to cancel the running turn: {error}",
                    error = error
                )
            })?;
        let mut notice = if outcome.interrupted {
            stand_down_prefix(&outcome)
        } else {
            burin_tui_util::localization::translate("Nothing to cancel.").to_string()
        };
        if let Some(command) = self.app.discard_deferred_conversation_command() {
            notice.push_str(&burin_tui_util::localized_format!(
                " Discarded queued {command}.",
                command = command
            ));
        }
        Ok(Some(notice))
    }

    fn quit(&mut self) -> CommandResult {
        self.app.request_quit(self.transport);
        Ok(None)
    }

    fn restart_harn(&mut self) -> CommandResult {
        if !self.app.restart_harn_supported {
            return Ok(Some(
                burin_tui_util::localization::translate("This TUI is connected to an external ACP endpoint; restart that server separately.")
                    .to_string(),
            ));
        }
        if self.app.session_id.is_none() {
            return Err(burin_tui_util::localization::translate(
                "No active session yet — engine still starting.",
            )
            .to_string());
        }
        self.app.restart_harn_requested = true;
        Ok(Some(
            burin_tui_util::localization::translate(
                "Restarting the Harn supervisor and reloading the current session.",
            )
            .to_string(),
        ))
    }

    // ---- Reports ----------------------------------------------------------

    fn cost_report(&mut self) -> CommandResult {
        let usage = self.app.runtime.usage();
        let spent = self.app.runtime.spent();
        Ok(Some(burin_tui_util::localized_format!(
            "LLM calls: {}, tool calls: {}, input/output tokens: {}↑/{}↓, {}${:.4}",
            usage.llm_calls,
            usage.tool_calls,
            usage.input_tokens,
            usage.output_tokens,
            spent.prefix(),
            spent.usd,
        )))
    }

    fn set_spend_limit(&mut self, args: &[String]) -> CommandResult {
        // No args: report the current cap + live spend (read-only).
        let current = self.app.runtime.spend_limits();
        match parse_limit_args(args)? {
            // A ceiling a person cannot account for reads as something done to
            // them (bc#8750). The resolver already knows which of the three
            // layers armed this number and says so in their words, and the cap
            // stops the run rather than warning, so both facts belong here
            // beside the number.
            None if current.is_unset() => Ok(Some(burin_tui_util::localized_format!("Spend limit: no cap ({}), spent {}${:.4} / {} tok this session. Set with /limit $1.50 or /limit 50000tok.",
                self.app.spend_ceiling_source.setting_name(),
                self.app.runtime.spent().prefix(),
                self.app.runtime.total_cost_usd(),
                self.app.runtime.total_tokens(),))),
            None => Ok(Some(burin_tui_util::localized_format!("Spend limit: {} from {}. Reaching it stops the run; you can raise it and continue. Spent {}${:.4} / {} tok this session. Set with /limit $1.50 or /limit 50000tok; /limit off to clear.",
                describe_limits(current),
                self.app.spend_ceiling_source.setting_name(),
                self.app.runtime.spent().prefix(),
                self.app.runtime.total_cost_usd(),
                self.app.runtime.total_tokens(),))),
            Some(limits) => {
                let source = agent_config::SpendDimensions::from_decided(
                    limits.max_cost_usd.is_some(),
                    limits.max_tokens.is_some(),
                )
                .map(agent_config::SpendCeilingSource::UserConfig)
                .unwrap_or(agent_config::SpendCeilingSource::OptedOut(
                    agent_config::SpendOptOutOwner::UserConfig,
                ));
                let persist = |config: &mut agent_config::AgentConfig| {
                    config.spending_limits = agent_config::SpendingLimitsConfig {
                        // `/limit off` has to say so explicitly now. An absent
                        // `maxCostUsd` means "take the product default", so
                        // clearing the fields alone would re-arm the default
                        // ceiling instead of removing it (bc#8376).
                        enabled: limits.max_cost_usd.is_some() || limits.max_tokens.is_some(),
                        max_cost_usd: limits.max_cost_usd,
                        max_tokens: limits.max_tokens,
                    };
                };
                match self.agent_config_path.as_deref() {
                    Some(path) => agent_config::update_at_path(path, persist),
                    None => agent_config::update(persist),
                }
                .map_err(|error| {
                    burin_tui_util::localized_format!(
                        "failed to save spend limit: {error}",
                        error = error
                    )
                })?;
                if let Some(session_id) = self.app.session_id.clone() {
                    self.transport
                        .notify(
                            burin_tui_protocol::method::SESSION_SET_BUDGET,
                            budget_rearm_params(&session_id, limits),
                        )
                        .map_err(|error| {
                            burin_tui_util::localized_format!("Saved the default for future Harn sessions, but failed to re-arm active Harn budget: {error}", error = error)
                        })?;
                    self.app.runtime.set_spend_limits(limits);
                    self.app.spend_ceiling_source = source;
                    if limits.is_unset() {
                        Ok(Some(
                            burin_tui_util::localization::translate("Spend limit cleared for this and future Harn sessions.").to_string(),
                        ))
                    } else {
                        Ok(Some(burin_tui_util::localized_format!("Spend limit set to {} for this and future Harn sessions.",
                            describe_limits(limits))))
                    }
                } else {
                    self.app.runtime.set_spend_limits(limits);
                    self.app.spend_ceiling_source = source;
                    if limits.is_unset() {
                        Ok(Some(burin_tui_util::localization::translate("Default spend limit cleared (no cap).").to_string()))
                    } else {
                        Ok(Some(burin_tui_util::localized_format!("Default spend limit set to {} for future Harn sessions.",
                            describe_limits(limits))))
                    }
                }
            }
        }
    }

    fn help(&mut self, args: &[String]) -> CommandResult {
        let query = args.join(" ");
        let mut help = burin_tui_commands::registry::format_help_for(&query);
        if let Some(custom_help) = format_custom_commands_help(&self.app.custom_commands, &query) {
            help.push_str("\n\n");
            help.push_str(&custom_help);
        }
        self.app
            .timeline
            .push_coded_notice(help, burin_tui_state::BURIN_REFERENCE_CODE);
        self.app.scroll = burin_tui_render::FOLLOW_TRANSCRIPT_TAIL;
        Ok(None)
    }

    fn integrations_action(&mut self, command: &str, args: &[String]) -> CommandResult {
        if command == "/mcp" {
            return self.mcp_action(args);
        }
        // The shared dispatcher resolves aliases before crossing this seam;
        // `/connectors` is an alias, while `/services` is the generated
        // registry's canonical command name.
        if command == "/services" {
            return self.connectors_action(args);
        }
        if command == "/lsp" {
            if args
                .first()
                .map(|arg| matches!(arg.as_str(), "status" | "list" | "servers"))
                .unwrap_or(true)
            {
                return Ok(Some(harn_driver::render_lsp_status(&self.app.project_root)));
            }
            return Ok(Some(
                burin_tui_util::localization::translate("Usage: /lsp [status]").to_string(),
            ));
        }
        self.not_wired(command, "")
    }

    fn permissions_action(&mut self, command: &str, args: &[String]) -> CommandResult {
        if command == "/sandbox" {
            if !args.is_empty() {
                return Err("Usage: /sandbox".into());
            }
            return self.app.open_project_permissions();
        }
        let local_args = PermissionActionArgs::from_tokens(args);
        let result = match command {
            // `None`: the interactive surface has no invocation-scoped
            // acknowledgement to apply, so the trust ledger decides — the same
            // resolution the running session evaluates under. `/permissions
            // trust` is how a person changes it here.
            "/permissions" => burin_tui_permissions::run_permissions_with_evaluator(
                &self.app.project_root,
                &local_args,
                burin_tui_engine::evaluate_permission_policy,
                None,
            ),
            "/approvals" => {
                burin_tui_permissions::run_approvals(&self.app.project_root, &local_args)
            }
            _ => return self.not_wired(command, ""),
        }
        .map_err(|error| {
            let message = error.to_string();
            message
                .strip_prefix("[usage] ")
                .unwrap_or(&message)
                .to_string()
        })?;
        Ok(Some(local_policy_notice(command, &result)))
    }

    fn trust_action(&mut self, args: &[String]) -> CommandResult {
        // The effective policy is rebuilt from the ledger at each approval and
        // at each turn's `runtime.pipeline_input`. The engine's own limits are
        // not, so a changed answer starts it again.
        let was_trusted = self.app.project_programs_allowed();
        let local_args = PermissionActionArgs::from_tokens(args);
        let notice = burin_tui_permissions::run_trust(&self.app.project_root, &local_args)
            .map_err(|error| {
                let message = error.to_string();
                message
                    .strip_prefix("[usage] ")
                    .unwrap_or(&message)
                    .to_string()
            })?;
        self.app.follow_workspace_trust(was_trusted);
        Ok(Some(notice))
    }

    fn external_actions_action(&mut self, command: &str, args: &[String]) -> CommandResult {
        Ok(Some(super::external_actions::run(command, args)?))
    }

    fn protected_profile_action(&mut self, args: &[String]) -> CommandResult {
        super::protected_profile::run(args).map(Some)
    }

    fn account_action(&mut self, action: &str, args: &[String]) -> CommandResult {
        super::account::run(self, action, args)
    }

    fn pending_prompt_action(&mut self, command: &str, args: &[String]) -> CommandResult {
        let Some(session_id) = self.app.session_id.clone() else {
            return Err(burin_tui_util::localization::translate(
                "No active session yet — engine still starting.",
            )
            .to_string());
        };
        let target = args.first().map(String::as_str);
        match command {
            "/pending" => {
                let request_id = self
                    .transport
                    .request(
                        burin_tui_protocol::method::SESSION_PENDING_PROMPTS,
                        serde_json::json!({ "sessionId": session_id }),
                    )
                    .map_err(|e| {
                        burin_tui_util::localized_format!("Could not reach the engine: {e}", e = e)
                    })?;
                self.app.track_command_response(
                    request_id,
                    crate::core::PendingCommandResponse::PendingPrompts,
                );
                Ok(None)
            }
            "/withdraw" => self.app.withdraw_pending_prompt(self.transport, target),
            "/replace" => {
                let text = args.get(1..).map(|tail| tail.join(" ")).unwrap_or_default();
                self.app
                    .replace_pending_prompt(self.transport, target, &text)
            }
            other => self.not_wired(other, ""),
        }
    }

    fn attach_action(&mut self, command: &str, args: &[String]) -> CommandResult {
        match command {
            "/attach" => {
                if args.iter().any(|arg| arg == "--help" || arg == "-h") {
                    return Ok(Some(local_agent_attach::attach_help()));
                }
                let options = local_agent_attach::parse_attach_options(args)
                    .map_err(|error| strip_usage_sentinel(&error.to_string()))?;
                let target = options
                    .base_url
                    .clone()
                    .unwrap_or_else(|| ".burin/local-agent-server.json".to_string());
                let action = if options.task.is_some() {
                    burin_tui_util::localization::translate("Submitting attach task")
                } else {
                    burin_tui_util::localization::translate("Inspecting attach server")
                };
                let json_output = options.json;
                let project_root = self.app.project_root.clone();
                let background = self.app.background_sender();
                std::thread::Builder::new()
                    .name("burin-attach".to_string())
                    .spawn(move || {
                        let message = match local_agent_attach::run_attach(&options, &project_root)
                        {
                            Ok(outcome) => {
                                local_agent_attach::format_attach_notice(&outcome, json_output)
                            }
                            Err(error) => {
                                burin_tui_util::localized_format!(
                                    "Attach failed: {}",
                                    strip_usage_sentinel(&error.to_string())
                                )
                            }
                        };
                        let _ = background.send(BackgroundUpdate::Notice(message));
                    })
                    .map_err(|error| {
                        burin_tui_util::localized_format!(
                            "failed to start attach worker: {error}",
                            error = error
                        )
                    })?;
                Ok(Some(burin_tui_util::localized_format!(
                    "{action} at {target}. Result will appear when ready.",
                    action = action,
                    target = target
                )))
            }
            _ => self.not_wired(command, ""),
        }
    }

    fn run_app_command(&mut self, command: &str, args: &[String]) -> CommandResult {
        if command == "/model" {
            return self.model_action(args);
        }
        if command == "/setup" {
            return self.setup_action(args);
        }
        match command {
            "/doctor" => Ok(Some(super::doctor::report(self.app, self.transport))),
            "/settings" => {
                self.app.open_overlay(UiOverlay::Settings);
                Ok(None)
            }
            "/report" => {
                self.app.open_support_report(&args.join(" "));
                Ok(None)
            }
            "/plan" => self.collaborative_plan_action(args),
            "/context" => {
                if let Some(result) = run_context_command(self.app, args) {
                    Ok(Some(result?))
                } else {
                    self.run_harn_pipeline_command(
                        "context",
                        args,
                        false,
                        &harn_driver::context_pipeline_input(&self.app.project_root),
                    )
                }
            }
            "/context-profile" => {
                self.run_harn_pipeline_command("context-profile", args, false, &Map::new())
            }
            "/flags" => Ok(Some(burin_tui_util::feature_flags::run_flags_command(
                args,
            )?)),
            "/computer" => Ok(Some(burin_tui_util::feature_flags::run_computer_command(
                args,
            )?)),
            "/env" => self.env_action(args),
            "/scan" => Ok(Some(
                burin_tui_util::env_profile_commands::render_repo_setup(
                    &burin_tui_util::env_profile_commands::record_repo_setup(
                        std::path::Path::new(&self.app.project_root),
                    )?,
                ),
            )),
            "/worktree-prune" => Ok(Some(
                burin_tui_util::worktree_prune::run_worktree_prune_command(
                    std::path::Path::new(&self.app.project_root),
                    args,
                )?,
            )),
            "/run" => self.run_program_action(args),
            "/image" => self.image_action(args),
            "/eval" => self.run_harn_pipeline_command("eval", args, true, &Map::new()),
            "/monitor-pr" => {
                let forwarded = harn_driver::pr_monitor_pipeline_args(args);
                self.run_harn_pipeline_command("pr-monitor", &forwarded, true, &Map::new())
            }
            "/library" => self.run_harn_pipeline_command("librarian", args, false, &Map::new()),
            "/goal" => self.run_session_goal_command(args),
            "/subagents" => self.subagents_action(args),
            "/gui" => Ok(Some(run_gui_handoff_command(
                &self.app.project_root,
                self.app.session_id.as_deref(),
                args,
            )?)),
            "/portal" => Ok(Some(run_portal_command(
                &self.app.project_root,
                self.app.session_id.as_deref(),
                args,
            )?)),
            "/notify" => {
                // Sub-args (`test`/`on`/`off`/`status`) keep their text-report
                // behavior; a bare `/notify` deep-links to the overlay's
                // Notifications section.
                if args.is_empty() {
                    self.app.open_overlay(UiOverlay::Settings);
                    self.app
                        .overlay_data
                        .settings
                        .focus_section(SettingsSection::Notifications);
                    Ok(None)
                } else {
                    Ok(Some(run_notify_command(self.app, args)?))
                }
            }
            "/lane" => Ok(Some(lane::run_lane_command(self.app, args)?)),
            "/analyze-feedback" => Ok(Some(
                burin_tui_util::feedback_analysis::analysis_target_notice(
                    &self.app.project_root,
                    self.app.session_id.as_deref(),
                    args,
                )?,
            )),
            "/usage" => Ok(Some(run_usage_command(self.app, args)?)),
            "/guard" => self.guard_action(args),
            "/workflow" => Ok(Some(run_workflow_command(&self.app.project_root, args)?)),
            "/workflows" => Ok(Some(run_workflows_command(&self.app.project_root, args)?)),
            "/inbox" => Ok(Some(run_inbox_command(&self.app.project_root, args)?)),
            "/import-pack" => {
                let outcome =
                    harnpack_import::run_import_pack_command(&self.app.project_root, args)
                        .map_err(|error| strip_usage_sentinel(&error.to_string()))?;
                Ok(Some(harnpack_import::format_import_pack_notice(&outcome)))
            }
            "/session" => self.session_action(args),
            "/rename" => self.rename_action(args),
            "/persona" => Ok(Some(run_native_harn_command(
                &self.app.project_root,
                harn_driver::persona_native_args(args),
                true,
            )?)),
            "/merge-captain" => Ok(Some(run_native_harn_command(
                &self.app.project_root,
                harn_driver::merge_captain_native_args(args),
                false,
            )?)),
            "/llama-server" => Ok(Some(run_llama_server_command(
                &self.app.project_root,
                args,
            )?)),
            "/ollama" => Ok(Some(run_ollama_command(&self.app.project_root, args)?)),
            _ => self.not_wired(command, ""),
        }
    }

    fn memory_action(&mut self, command: &str, args: &[String]) -> CommandResult {
        match command {
            "/memory" => {
                let result = harn_driver::run_memory_pipeline(&self.app.project_root, args)
                    .map_err(|error| strip_usage_sentinel(&error.to_string()))?;
                Ok(Some(harn_command_notice(&result)))
            }
            "/checks" => {
                let checks_args: Vec<String> = std::iter::once("checks".to_string())
                    .chain(args.iter().cloned())
                    .collect();
                let result = harn_driver::run_memory_pipeline(&self.app.project_root, &checks_args)
                    .map_err(|error| strip_usage_sentinel(&error.to_string()))?;
                Ok(Some(harn_command_notice(&result)))
            }
            "/skill" => match skills::run_skill_command(
                &self.app.project_root,
                args,
                self.app.session_id.as_deref(),
            )? {
                skills::SkillCommandOutput::Notice(message) => Ok(Some(message)),
                skills::SkillCommandOutput::Prompt { notice, prompt } => {
                    if self.app.session_id.is_none() {
                        return Err(burin_tui_util::localization::translate(
                            "No active session yet - engine still starting.",
                        )
                        .to_string());
                    }
                    self.app
                        .submit_text(self.transport, &prompt)
                        .map_err(|error| {
                            burin_tui_util::localized_format!(
                                "failed to submit skill prompt: {error}",
                                error = error
                            )
                        })?;
                    Ok(Some(notice))
                }
            },
            "/skills" => Ok(Some(skills::run_skills_command(
                &self.app.host_session_controls,
                &self.app.project_root,
                self.app.active_skills.items(),
                args,
            )?)),
            "/harn-skills" => Ok(Some(
                burin_tui_util::harn_skills::run_command(&self.app.project_root, args)
                    .map_err(|error| strip_usage_sentinel(&error.to_string()))?,
            )),
            "/learn" if args.first().map(String::as_str) == Some("accept") => {
                self.run_harn_pipeline_command_with_project_write("learn", args, false, &Map::new())
            }
            "/learn" => self.run_harn_pipeline_command("learn", args, false, &Map::new()),
            _ => self.not_wired(command, ""),
        }
    }

    fn voice_action(&mut self, args: &[String]) -> CommandResult {
        Ok(Some(voice::run_voice_command(args)))
    }

    fn anchor_action(&mut self, command: &str, args: &[String]) -> CommandResult {
        match command {
            "/roots" | "/add-root" | "/reanchor" => {
                let session_id = self.app.session_id.clone().ok_or_else(|| {
                    burin_tui_util::localization::translate(
                        "No active session yet - engine still starting.",
                    )
                    .to_string()
                })?;
                let request = workspace_anchor::parse_workspace_anchor_command(
                    &self.app.project_root,
                    command,
                    args,
                )
                .map_err(|error| strip_usage_sentinel(&error.to_string()))?;
                let method = workspace_anchor_method(&request);
                let params = request.acp_params(&session_id);
                let request_id = self.transport.request(method, params).map_err(|error| {
                    burin_tui_util::localized_format!(
                        "Could not reach the engine: {error}",
                        error = error
                    )
                })?;
                let notice = request.loading_notice();
                self.app.track_command_response(
                    request_id,
                    PendingCommandResponse::WorkspaceAnchor(request),
                );
                Ok(Some(notice))
            }
            "/fork-to-new-session" => {
                if !self.app.session_load_supported {
                    return Err(
                        burin_tui_util::localization::translate("This Harn runtime does not advertise loadSession; upgrade Harn to switch forked sessions.")
                            .to_string(),
                    );
                }
                if self.app.pending_session_load.is_some()
                    || self.app.queued_fork_to_new_session_load.is_some()
                    || self.app.queued_workspace_anchor_request.is_some()
                {
                    return Err(burin_tui_util::localization::translate(
                        "A session handoff is already in progress.",
                    )
                    .to_string());
                }
                let reanchor = workspace_anchor::parse_fork_to_new_session_command(
                    &self.app.project_root,
                    args,
                )
                .map_err(|error| strip_usage_sentinel(&error.to_string()))?;
                let anchor_notice = reanchor.loading_notice();
                self.app.request_canonical_fork(
                    self.transport,
                    false,
                    String::new(),
                    Some(reanchor),
                )?;
                Ok(Some(burin_tui_util::localized_format!(
                    "Forking active session. {anchor_notice}",
                    anchor_notice = anchor_notice
                )))
            }
            _ => self.not_wired(command, ""),
        }
    }

    fn tool_call_action(&mut self, command: &str, args: &[String]) -> CommandResult {
        super::tool_calls::run(self, command, args)
    }

    fn review_action(&mut self, args: &[String]) -> CommandResult {
        match parse_review_action(args)? {
            ReviewAction::Apply { mode } => {
                let mode = mode.unwrap_or(self.app.fs_apply_mode);
                apply_review_decisions(self.app, self.transport, mode).map(Some)
            }
            ReviewAction::Clear => {
                self.app.overlay_data.review.clear_turn();
                self.app.close_overlay();
                Ok(Some(
                    burin_tui_util::localization::translate(
                        "Cleared the review pane for this turn.",
                    )
                    .to_string(),
                ))
            }
            ReviewAction::ToggleStructural => {
                let on = self.app.overlay_data.review.toggle_structural();
                Ok(Some(burin_tui_util::localized_format!(
                    "Structural diff overlay {}.",
                    super::util::enabled_word(on)
                )))
            }
        }
    }

    fn apply_command_action(&mut self, command: &str, args: &[String]) -> CommandResult {
        match command {
            "/apply" => {
                if args.is_empty()
                    && (self.app.plan_workspace.is_some()
                        || self.app.fs_apply_mode == FsApplyMode::Live)
                {
                    return self.apply_canonical_plan();
                }
                let paths = staged_fs_paths("/apply", args)?;
                let Some(session_id) = self.app.session_id.as_deref() else {
                    return Err(burin_tui_util::localization::translate(
                        "No active session yet — engine still starting.",
                    )
                    .to_string());
                };
                self.transport
                    .request(
                        burin_tui_protocol::method::SESSION_FS_COMMIT_STAGED,
                        burin_tui_protocol::session_fs_commit_staged_params(session_id, &paths),
                    )
                    .map_err(|error| {
                        burin_tui_util::localized_format!(
                            "failed to commit Harn staged writes: {error}",
                            error = error
                        )
                    })?;
                let scope = if paths.is_empty() {
                    burin_tui_util::localization::translate("all staged writes").to_string()
                } else {
                    burin_tui_util::localized_format!("{} staged path(s)", paths.len())
                };
                Ok(Some(burin_tui_util::localized_format!(
                    "Requested commit of {scope}.",
                    scope = scope
                )))
            }
            "/discard-staged" => {
                let paths = staged_fs_paths("/discard-staged", args)?;
                let Some(session_id) = self.app.session_id.as_deref() else {
                    return Err(burin_tui_util::localization::translate(
                        "No active session yet — engine still starting.",
                    )
                    .to_string());
                };
                self.transport
                    .request(
                        burin_tui_protocol::method::SESSION_FS_DISCARD_STAGED,
                        burin_tui_protocol::session_fs_discard_staged_params(session_id, &paths),
                    )
                    .map_err(|error| {
                        burin_tui_util::localized_format!(
                            "failed to discard Harn staged writes: {error}",
                            error = error
                        )
                    })?;
                let scope = if paths.is_empty() {
                    burin_tui_util::localization::translate("all staged writes").to_string()
                } else {
                    burin_tui_util::localized_format!("{} staged path(s)", paths.len())
                };
                Ok(Some(burin_tui_util::localized_format!(
                    "Requested discard of {scope}.",
                    scope = scope
                )))
            }
            _ => self.not_wired(command, ""),
        }
    }

    fn feedback_action(
        &mut self,
        command: &str,
        rating: Option<&str>,
        args: &[String],
    ) -> CommandResult {
        match (command, rating) {
            ("/feedback", None) if args.is_empty() => {
                self.app.open_overlay(UiOverlay::FeedbackModal);
                Ok(None)
            }
            ("/feedback", None) => self.app.record_feedback("note", &args.join(" ")).map(Some),
            ("/good" | "/bad", Some(kind)) => {
                let text = if args.is_empty() {
                    burin_tui_util::localized_format!("{kind} turn", kind = kind)
                } else {
                    args.join(" ")
                };
                self.app.record_feedback(kind, &text).map(Some)
            }
            _ => self.not_wired(command, ""),
        }
    }
}
