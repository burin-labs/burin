//! The in-flight turn: steering, skills, follow-ups, plans, and feedback.
//!
//! Everything scoped to one prompt turn rather than to the session.
//!
//! Split out of the former 2434-line `impl App` block; the state itself
//! stays in [`super::App`].

use anyhow::Result;
use burin_tui_engine::AcpClientTransport;
use burin_tui_render::{ApprovalRequest, ApprovalState};
use burin_tui_session_core::TurnAccumulator;
use burin_tui_state::MessageRole;
use burin_tui_util::skill_state::{
    merge_loaded_skill_state, merge_skill_states, SkillStateSnapshot,
};
use serde_json::Value;

use super::super::followups::{append_follow_up_metric, FollowUpMetricEvent, FollowUpSuggestion};

// The state, the helper types, and the free functions these methods use
// all live in the parent module.
use super::queued_prompts::PromptQueueOrigin;
use super::*;

impl App {
    /// True iff a turn is running on the wire: our `session/prompt` is
    /// outstanding, or Harn opened one for a delivery prompt. Only the paths
    /// that talk to that turn (cancel, delivery routing, the release check)
    /// ask this; every "is this session busy?" guard asks
    /// [`App::turn_in_flight`].
    pub fn is_turn_active(&self) -> bool {
        self.active_prompt_id.is_some() || self.harn_opened_turn.is_some()
    }

    /// Forget the running turn's identity, returning whether one was running.
    pub(crate) fn take_turn_identity(&mut self) -> bool {
        let was_active = self.is_turn_active();
        self.card_approvals.clear();
        self.active_prompt_id = None;
        self.harn_opened_turn = None;
        was_active
    }

    /// True iff a turn holds this session: its prompt is on the wire, or it is
    /// parked on the pre-turn checkpoint and will be sent when that lands. A
    /// parked prompt is already on the transcript and the clock is running, so
    /// anything that must not start alongside a turn (another prompt, a session
    /// switch, a model change) waits for it too.
    pub fn turn_in_flight(&self) -> bool {
        self.is_turn_active()
            || self.pending_checkpoint_submission.is_some()
            || self.prompt_take_back.is_some()
    }

    /// True while a submitted prompt is holding the session before it reaches
    /// Harn. Remote steer cannot be routed until this checkpoint resolves.
    pub fn turn_waiting_for_checkpoint(&self) -> bool {
        self.turn_in_flight() && !self.is_turn_active()
    }

    /// The turn ended. Rows Harn inserted are done; a row it still holds
    /// stays, because Harn opens the next turn with it.
    pub fn clear_turn_steering(&mut self) {
        self.pending_steering
            .retain(|message| message.status != PendingSteeringStatus::Accepted);
        for message in &mut self.pending_steering {
            message.turn_ended |= message.status == PendingSteeringStatus::Queued;
        }
    }

    /// Milliseconds elapsed since the active turn entered the running state, or
    /// `None` when no turn is running. Fed to [`TurnAccumulator::apply`] so its
    /// one-shot time-to-first-token reading uses the same turn-relative clock the
    /// headless driver measures. `None` off-turn (the accumulator then leaves
    /// TTFT unset), matching the header, which only reports elapsed while running.
    pub(crate) fn turn_elapsed_ms(&self) -> Option<u64> {
        self.runtime
            .running_header(std::time::Instant::now())
            .map(|header| header.elapsed.as_millis() as u64)
    }

    /// Show `mode` and run the next turns in it. Returns what to tell the
    /// person, which names the running turn's mode when that one differs.
    pub fn choose_mode(&mut self, mode: burin_tui_state::AgentMode) -> String {
        self.runtime.set_mode(mode);
        if self.is_turn_active() && self.turn_mode != mode {
            burin_tui_util::localized_format!(
                "Mode set to {mode}. The running turn stays in {running}.",
                mode = mode.as_str(),
                running = self.turn_mode.as_str()
            )
        } else {
            burin_tui_util::localized_format!("Mode set to {mode}.", mode = mode.as_str())
        }
    }

    pub fn has_follow_up_suggestions(&self) -> bool {
        !self.follow_up_suggestions.is_empty()
    }

    pub fn activate_skill(&mut self, name: String, iteration: u64, reason: Option<String>) {
        self.active_skills
            .activate(name.clone(), iteration, reason.clone());
        merge_loaded_skill_state(
            &mut self.skill_states,
            name,
            Some(iteration),
            reason,
            Vec::new(),
        );
    }

    pub fn deactivate_skill(&mut self, name: &str) {
        self.active_skills.deactivate(name);
    }

    pub fn scope_skill_tools(&mut self, name: String, allowed_tools: Vec<String>) {
        self.active_skills
            .scope_tools(name.clone(), allowed_tools.clone());
        merge_loaded_skill_state(&mut self.skill_states, name, None, None, allowed_tools);
    }

    pub fn merge_skill_states(&mut self, states: Vec<SkillStateSnapshot>) {
        merge_skill_states(&mut self.skill_states, states);
    }

    pub fn set_follow_up_suggestions(&mut self, suggestions: Vec<FollowUpSuggestion>) {
        self.follow_up_suggestions = suggestions;
    }

    pub fn record_follow_up_suggestions_shown(&mut self) {
        let _ = append_follow_up_metric(
            &self.project_root,
            self.session_id.as_deref(),
            FollowUpMetricEvent::Shown,
            &self.follow_up_suggestions,
            None,
        );
    }

    pub fn clear_follow_up_suggestions(&mut self) {
        self.follow_up_suggestions.clear();
    }

    pub fn dismiss_follow_up_suggestions(&mut self) {
        let _ = append_follow_up_metric(
            &self.project_root,
            self.session_id.as_deref(),
            FollowUpMetricEvent::Dismissed,
            &self.follow_up_suggestions,
            None,
        );
        self.clear_follow_up_suggestions();
    }

    pub fn accept_follow_up_suggestion(&mut self, index: usize) {
        let Some(suggestion) = self.follow_up_suggestions.get(index).cloned() else {
            return;
        };
        if !self.composer.is_empty() {
            self.set_ui_notice(Some(
                "Clear the composer before accepting a follow-up.".to_string(),
            ));
            return;
        }
        let _ = append_follow_up_metric(
            &self.project_root,
            self.session_id.as_deref(),
            FollowUpMetricEvent::Accepted,
            &self.follow_up_suggestions,
            Some(index),
        );
        self.follow_up_suggestions.clear();
        self.composer.set_text(&suggestion.prompt);
        self.composer_menu = None;
        self.set_ui_notice(Some(format!("Prepared follow-up: {}", suggestion.label)));
    }

    /// Submit `text` as a `session/prompt`, appending the user bubble and
    /// recording the in-flight prompt id. No-op when there is nothing to send,
    /// no session yet, or a turn is already running. Shared by the composer
    /// submit path and the `/plan <task>` command route.
    pub fn submit_text(&mut self, transport: &dyn AcpClientTransport, text: &str) -> Result<()> {
        self.submit_prompt_blocks(
            transport,
            text,
            vec![serde_json::json!({ "type": "text", "text": text.trim() })],
        )
    }

    /// Submit already-built ACP content blocks for a composer prompt.
    pub fn submit_prompt_blocks(
        &mut self,
        transport: &dyn AcpClientTransport,
        text: &str,
        blocks: Vec<Value>,
    ) -> Result<()> {
        if !text.trim().is_empty() {
            super::super::monitor::resume(self);
        }
        self.submit_prompt_blocks_inner(
            transport,
            text,
            blocks,
            None,
            self.runtime.mode(),
            PromptQueueOrigin::New,
        )
    }

    /// Steer the running turn with `text`, whatever the person's composer
    /// setting says, and return the delivery prompt's request id.
    ///
    /// The composer setting answers "what should my typing mean while a turn is
    /// running", which is a question about this keyboard. A control arriving on
    /// the socket has already named the verb, and its answer reports the steer's
    /// insertion. `message_id` is the controller's id for the message, if it
    /// named one. The caller checks that a turn is running.
    pub fn submit_text_as_steer(
        &mut self,
        transport: &dyn AcpClientTransport,
        text: &str,
        message_id: Option<String>,
        objective: Option<&str>,
    ) -> Result<u64> {
        let Some(session_id) = self.session_id.clone() else {
            anyhow::bail!("no session is active");
        };
        self.follow_up_suggestions.clear();
        self.send_mid_turn_delivery(
            transport,
            &session_id,
            text.trim(),
            vec![serde_json::json!({ "type": "text", "text": text.trim() })],
            None,
            message_id,
            objective,
            self.runtime.mode(),
            burin_tui_util::session_config::MidTurnDelivery::Steer.plan(),
        )
    }

    /// Reuse a submitted message's row, recreating it if restoration removed it.
    pub(in crate::core) fn submit_prompt_blocks_with_existing_echo(
        &mut self,
        transport: &dyn AcpClientTransport,
        text: &str,
        blocks: Vec<Value>,
        echoed_message_id: String,
        mode: burin_tui_state::AgentMode,
    ) -> Result<()> {
        self.submit_prompt_blocks_inner(
            transport,
            text,
            blocks,
            Some(echoed_message_id),
            mode,
            PromptQueueOrigin::New,
        )
    }

    pub(super) fn submit_queued_prompt(
        &mut self,
        transport: &dyn AcpClientTransport,
        queued: QueuedPrompt,
    ) -> Result<()> {
        self.submit_prompt_blocks_inner(
            transport,
            &queued.text,
            queued.blocks,
            Some(queued.echoed_message_id),
            queued.mode,
            PromptQueueOrigin::Retry,
        )
    }

    /// `mode` is the one shown when the person sent the message. A stricter
    /// one chosen while it waited wins.
    fn submit_prompt_blocks_inner(
        &mut self,
        transport: &dyn AcpClientTransport,
        text: &str,
        blocks: Vec<Value>,
        echoed_message_id: Option<String>,
        mode: burin_tui_state::AgentMode,
        queue_origin: PromptQueueOrigin,
    ) -> Result<()> {
        let mode = mode.or_stricter(self.runtime.mode());
        if self.pending_privacy_edit.is_some() {
            anyhow::bail!("Model requests are stopped while privacy settings are being applied.");
        }
        let text = text.trim();
        if text.is_empty() && blocks.len() <= 1 {
            return Ok(());
        }
        if self
            .offline_demo
            .as_ref()
            .is_some_and(|demo| !demo.allows_prompt(text, blocks.len()))
        {
            self.set_notice(burin_tui_util::localization::translate("This session only plays a recorded sample. To ask your own question, add a provider key with /keys and allow online AI in /setup privacy, then quit and reopen Burin."));
            return Ok(());
        }
        // Starting work is an answer to the session-open trust question: the
        // user read it and moved on. Resolve it here rather than leaving the
        // card mounted, where the turn's first tool approval would overwrite it
        // and the question would vanish unanswered.
        self.decline_pending_workspace_trust_card();
        // The engine opens the session asynchronously, so the first thing a
        // user types can arrive before there is anywhere to send it. The
        // composer has already been emptied by then (`actions::submit` takes
        // its text before this is reached), so returning here used to destroy
        // the message: no transcript row, no queue entry, nothing to recall.
        // Hold it instead. `request_queued_prompt_delivery` sends it as soon as
        // a session exists, which is the same contract a mid-turn `queue`
        // delivery already has, so there is one queue and one delivery path
        // rather than a second holding pen for startup.
        let Some(session_id) = self.session_id.clone() else {
            self.enqueue_prompt(text, blocks, echoed_message_id, mode, queue_origin);
            self.set_notice("Queued. It will be sent as soon as the engine is ready.");
            self.scroll = FOLLOW_TRANSCRIPT_TAIL;
            return Ok(());
        };
        // An earlier prompt is parked on its pre-turn checkpoint. Sending this
        // one now would put it on the wire ahead of that prompt, and there is
        // no running turn to inject into yet. Refuse by name rather than queue:
        // a queue entry would be stranded if Esc then withdraws the parked
        // prompt. The composer's own submit refuses earlier; this covers every
        // other caller (slash commands, skills, takeover prompts), each of
        // which reports the error.
        if self.turn_waiting_for_checkpoint() {
            anyhow::bail!("the previous message is still waiting on its safety checkpoint");
        }
        if self.privacy_holds_message(transport) {
            self.enqueue_prompt(text, blocks, echoed_message_id, mode, queue_origin);
            self.scroll = FOLLOW_TRANSCRIPT_TAIL;
            return Ok(());
        }
        let loading_session =
            self.pending_session_load.is_some() || self.pending_session_recap_restore.is_some();
        let clearing_goal = self.session_goal_clear_pending_or_failed();
        let resetting_session = self.pending_session_reset.is_some();
        if resetting_session
            || loading_session
            || clearing_goal
            || (!self.is_turn_active() && !self.session_inputs_ready())
        {
            self.enqueue_prompt(text, blocks, echoed_message_id, mode, queue_origin);
            self.sync_session_inputs(transport)?;
            if self.session_reset_failed() {
                self.set_ui_notice_sticky(Some(
                    "Could not start a new conversation. Retry /clear before sending a message."
                        .into(),
                ));
                return Ok(());
            }
            if !resetting_session && !loading_session && self.session_goal_clear_failed() {
                self.set_ui_notice_sticky(Some("Could not finish clearing the previous goal. Retry /clear before sending a message.".into()));
                return Ok(());
            }
            self.set_ui_notice(Some(if resetting_session {
                "Finishing the conversation reset before sending your message.".into()
            } else if loading_session {
                "Waiting for the selected conversation before sending your message.".into()
            } else if clearing_goal {
                "Finishing the conversation reset before sending your message.".into()
            } else {
                "Preparing secrets and variables before sending your message.".into()
            }));
            return Ok(());
        }
        // A message submitted while a turn runs is a delivery prompt: the
        // person's setting says whether it steers this turn, interrupts it, or
        // waits for a turn of its own. It renders here, chronologically; we do
        // NOT touch `active_prompt_id`, because the running turn is still the
        // one on the wire.
        // Between turns Harn may still hold messages that will open the next
        // one; a plain prompt would race them, so this one queues behind them.
        if self.is_turn_active() || self.prompt_deliveries.has_live() {
            self.follow_up_suggestions.clear();
            let plan = if self.is_turn_active() {
                self.mid_turn_delivery.plan()
            } else {
                burin_tui_util::session_config::MidTurnDelivery::Queue.plan()
            };
            return self.deliver_mid_turn(
                transport,
                &session_id,
                text,
                blocks,
                echoed_message_id,
                mode,
                plan,
            );
        }
        // Open a fresh tool-call namespace for the new turn. Harn restarts
        // tool-call ids per turn (`tc_1`, `tc_3`, ...), so without this a reused
        // id in this turn would mutate the previous turn's tool card instead of
        // starting a new row (the cross-turn row-collision defect). A mid-turn
        // delivery above does NOT begin a turn — its ids continue this one.
        self.timeline.begin_turn();
        let echo_id = self.ensure_prompt_echo(text, echoed_message_id.as_deref());
        let prompt_identity = self.prompt_identity(&echo_id);
        self.begin_turn_state(text, Some(prompt_identity.clone()), mode);
        self.warn_if_shown_chat_was_deleted();
        let mut params = burin_tui_protocol::session_prompt_content_params(&session_id, blocks);
        params["messageId"] = serde_json::json!(prompt_identity);
        // A prompt that was not stored before its checkpoint is stored now,
        // ahead of everything the turn does first.
        params["saveOnArrival"] = serde_json::json!(true);
        self.request_turn(transport, params)?;
        if let Some(demo) = self.offline_demo.as_mut() {
            demo.mark_submitted();
        }
        Ok(())
    }

    /// Put the prompt of a turn that has begun on the wire. A prompt that could
    /// not be sent ends its turn, so the app never shows work nobody does.
    pub(super) fn request_turn(
        &mut self,
        transport: &dyn AcpClientTransport,
        params: Value,
    ) -> Result<()> {
        match transport.request(burin_tui_protocol::method::SESSION_PROMPT, params) {
            Ok(id) => {
                self.active_prompt_id = Some(id);
                Ok(())
            }
            Err(error) => {
                self.runtime.set_running_phase(None);
                self.runtime.set_status(burin_tui_state::AgentStatus::Idle);
                Err(error)
            }
        }
    }

    /// Reset per-turn state as a turn starts, whether this client submitted
    /// its prompt or Harn opened it for a delivery prompt. `task` is the
    /// message the turn starts with; `prompt_identity` is the rewind identity
    /// of a prompt this client submitted (`None` for a Harn-opened turn).
    pub(super) fn begin_turn_state(
        &mut self,
        task: &str,
        prompt_identity: Option<String>,
        mode: burin_tui_state::AgentMode,
    ) {
        self.turn_mode = mode;
        // Harn-held rows open later turns; a failed row has been read.
        self.pending_steering
            .retain(|message| message.status == PendingSteeringStatus::Queued);
        self.scroll = FOLLOW_TRANSCRIPT_TAIL;
        self.clear_notices();
        self.follow_up_suggestions.clear();
        self.active_skills.clear();
        self.skill_states.clear();
        // Fresh turn -> fresh per-turn reduction (burin#3754). Mirrors where the
        // headless driver default-constructs its `DrainedPromptTurn`; the
        // session-cumulative HUD counters on `runtime` are intentionally NOT
        // reset here (cost/tokens/llm_calls persist across turns). Snapshot the
        // call-count baselines so later accumulator syncs remap instead of
        // double-counting (burin#5343).
        self.runtime.begin_turn_usage();
        self.turn_acc = TurnAccumulator::default();
        // Drop any prior turn's captured `runtime.set_result` so a Response-only
        // reply fallback never surfaces a stale message on the next turn.
        self.turn_final_reply = None;
        self.turn_route = self.host_session_controls.selected_model().route();
        // A new turn starts a fresh review window (mirrors the TS `clearTurn`).
        self.clear_review();
        self.runtime.mark_running(None);
        self.ignore_late_turn_frames = false;
        self.stopped_tool_calls.clear();
        // The pipeline reads the turn's message from `pipeline_input.task`. A
        // blank task after the first turn makes Harn record no user turn, and
        // the model resumes the previous task instead (bc#9204).
        self.host_session_controls
            .set_turn_prompt(task, prompt_identity, Some(mode.as_str()));
        // The pipeline writes a completion receipt only when its gate decides,
        // so a turn without one would otherwise report the previous turn's
        // verdict at settle time.
        self.host_session_controls.set_completion_receipt(None);
        // From here the warm only competes with this turn for the CPU. Every
        // module it already wrote stays in the cache, and this turn compiles
        // the rest.
        if let Some(warm) = self.first_use_warm.take() {
            warm.stop();
        }
    }

    /// Adopt a canonical Harn plan document from either live delivery or
    /// session replay. The same path reconstructs latest revision, unresolved
    /// comments, and resolution receipts without a TUI persistence layer.
    pub fn record_plan_document(&mut self, session_id: &str, document: Option<&Value>) {
        if self.session_id.as_deref() != Some(session_id) {
            return;
        }
        let Some(document) = document
            .cloned()
            .and_then(|value| serde_json::from_value(value).ok())
        else {
            return;
        };
        if let Some(workspace) = self.plan_workspace.as_mut() {
            workspace.adopt_document(document);
        } else {
            self.plan_workspace = Some(super::PlanWorkspace::new(document));
        }
        self.open_overlay(burin_tui_state::Overlay::PlanWorkspace);
    }

    pub fn request_queued_plan_execution(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<()> {
        let Some(prompt) = self.queued_plan_execution.take() else {
            return Ok(());
        };
        if self.session_id.is_none() {
            self.queued_plan_execution = Some(prompt);
            anyhow::bail!("cannot execute approved plan before a session is active");
        }
        if self.turn_in_flight() {
            self.queued_plan_execution = Some(prompt);
            return Ok(());
        }
        self.runtime.set_mode(burin_tui_state::AgentMode::Agent);
        self.close_overlay();
        if let Err(error) = self.send_as_burin(|app| app.submit_text(transport, &prompt)) {
            self.queued_plan_execution = Some(prompt);
            return Err(error);
        }
        Ok(())
    }

    /// True iff the user has already chosen "always allow this session" for
    /// `tool_name` (case-sensitive, matching harn's tool names). Consulted by
    /// the interactive permission path to skip re-prompting.
    pub fn is_tool_session_allowed(&self, tool_name: &str) -> bool {
        self.session_allowed_tools.contains(tool_name)
    }

    /// Remember one exact command for this session. Both approval cards read
    /// the rule through the evaluator.
    pub fn remember_session_command(&mut self, tool_name: &str, command: &str) {
        let rule = burin_tui_permissions::session_command_rule(tool_name, command);
        if !self
            .session_command_rules
            .iter()
            .any(|held| held.id == rule.id)
        {
            self.session_command_rules.push(rule);
        }
    }

    /// Drop this tool's remembered commands; other tools keep theirs.
    pub fn forget_session_commands(&mut self, tool_name: &str) {
        self.session_command_rules
            .retain(|rule| !rule.r#match.is_for_tool(tool_name));
    }

    /// Hold a yes on a card until its call reaches its gate or ends, so two
    /// identical calls each answer their own gate.
    pub fn note_card_approval(&mut self, tool_call_id: &str, tool_name: &str, command: &str) {
        self.card_approvals.push(CardApproval {
            tool_call_id: burin_tui_session_core::tool_call_dedup_key(tool_call_id).to_string(),
            tool_name: tool_name.to_string(),
            command: command.to_string(),
        });
    }

    /// Spend one card's yes on the gate for this tool and exact command.
    pub fn consume_card_approval(&mut self, tool_name: &str, command: &str) -> bool {
        let Some(index) = self
            .card_approvals
            .iter()
            .position(|held| held.tool_name == tool_name && held.command == command)
        else {
            return false;
        };
        self.card_approvals.remove(index);
        true
    }

    /// A call that ended without reaching its gate leaves no yes behind.
    pub(crate) fn release_card_approval(&mut self, tool_call_id: &str) {
        self.card_approvals
            .retain(|held| held.tool_call_id != tool_call_id);
    }

    pub fn is_tool_session_denied(&self, tool_name: &str) -> bool {
        self.session_denied_tools.contains(tool_name)
    }

    /// Park a program-runner approval on the existing modal, behind any card
    /// that is already open.
    pub(super) fn park_program_approval(
        &mut self,
        request: ApprovalRequest,
        reply: std::sync::mpsc::Sender<crate::commands::run_program::ProgramApprovalDecision>,
    ) {
        if self.is_tool_session_denied(&request.tool_name) {
            let decision = burin_tui_render::permission_reject_option_id(&request)
                .map(|id| {
                    crate::commands::run_program::ProgramApprovalDecision::Selected(id.to_string())
                })
                .unwrap_or(crate::commands::run_program::ProgramApprovalDecision::Cancelled);
            let _ = reply.send(decision);
            return;
        }
        // Honor an existing session allowlist so "always allow this session"
        // covers program-runner tools too.
        if self.is_tool_session_allowed(&request.tool_name) {
            let decision = burin_tui_render::permission_grant_option_id(&request)
                .map(|id| {
                    crate::commands::run_program::ProgramApprovalDecision::Selected(id.to_string())
                })
                .unwrap_or(crate::commands::run_program::ProgramApprovalDecision::Cancelled);
            let _ = reply.send(decision);
            return;
        }
        self.runtime.set_running_tool(&request.tool_name);
        self.show_or_queue_approval(PendingApproval {
            request,
            state: ApprovalState::new(),
            wire_id: Value::Null,
            reply_kind: ApprovalReplyKind::AcpPermission,
            program_reply: Some(reply),
            grants_workspace_trust: false,
            session_command: None,
            tool_call_id: None,
        });
    }

    pub fn record_feedback(&mut self, kind: &str, text: &str) -> Result<String, String> {
        let context = self.feedback_context();
        let write = append_feedback(
            &self.project_root,
            self.session_id.as_deref(),
            kind,
            text,
            &context,
        );
        let write = match write {
            Ok(write) => {
                self.persistence_state
                    .record_success(ConversationPersistenceFailureStage::FeedbackWrite);
                write
            }
            Err(error) => {
                let already_failed = self
                    .persistence_state
                    .is_failed_at(ConversationPersistenceFailureStage::FeedbackWrite);
                self.persistence_state = ConversationPersistenceState::Failed {
                    stage: ConversationPersistenceFailureStage::FeedbackWrite,
                    reason: error.clone(),
                };
                if !already_failed {
                    self.set_ui_notice_sticky(Some(format!("Feedback not saved: {error}")));
                }
                return Err(error);
            }
        };
        self.overlay_data.feedback =
            feedback_pane(&self.project_root, self.session_id.as_deref(), "");
        Ok(feedback_receipt(
            self.overlay_data.feedback.existing_count,
            kind,
            &write.ts,
            text,
        ))
    }

    /// Capture the point-in-time context a feedback note should anchor to: the
    /// last few transcript messages, the current status-bar text, and any tool
    /// calls still in flight, plus the pinned harn version. Downstream analysis
    /// (portal, `analyze-burin-feedback`) reads this to place the note against
    /// what the user was looking at. Fields the TUI cannot supply (`span_id`,
    /// `screenshot_path`) stay `None` — an honest null, not a broken instrument.
    fn feedback_context(&self) -> FeedbackContext {
        /// Cap on transcript messages embedded in the snapshot — enough to
        /// anchor the note without copying the whole session.
        const MAX_SNAPSHOT_MESSAGES: usize = 6;
        /// Cap on per-message text so a long turn cannot bloat the feedback log.
        const MAX_SNAPSHOT_MESSAGE_CHARS: usize = 2_000;

        let all_messages = self.timeline.messages().collect::<Vec<_>>();
        let start = all_messages.len().saturating_sub(MAX_SNAPSHOT_MESSAGES);
        let last_messages = all_messages[start..]
            .iter()
            .map(|message| {
                let role = match message.role {
                    MessageRole::User => "user",
                    MessageRole::Assistant => "assistant",
                    MessageRole::System => "system",
                };
                serde_json::json!({
                    "role": role,
                    "text": message
                        .text
                        .chars()
                        .take(MAX_SNAPSHOT_MESSAGE_CHARS)
                        .collect::<String>(),
                })
            })
            .collect::<Vec<_>>();

        let pending_tool_calls = self
            .timeline
            .tool_calls()
            .filter(|entry| !entry.status.is_terminal())
            .map(|entry| {
                let status = entry.status.label();
                serde_json::json!({
                    "id": entry.id,
                    "name": entry.name,
                    "status": status,
                    "inputPreview": entry.input_preview,
                })
            })
            .collect::<Vec<_>>();

        let snapshot = serde_json::json!({
            "lastMessages": last_messages,
            "statusBar": self.notice_text(),
            "pendingToolCalls": pending_tool_calls,
        });

        FeedbackContext {
            snapshot: Some(snapshot),
            harn_version: burin_tui_util::session_commands::pinned_harn_version(&self.project_root),
            span_id: None,
            node_id: self
                .harn_timeline
                .nodes()
                .last()
                .map(|node| node.id.clone()),
            screenshot_path: None,
        }
    }
}
