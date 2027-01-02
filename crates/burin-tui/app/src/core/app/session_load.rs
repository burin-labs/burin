//! Loading a stored session and replaying its timeline.
//!
//! Covers the request, the events buffered while it is in flight, adopting
//! the snapshot, and the Harn-side timeline subscription.
//!
//! Split out of the former 2434-line `impl App` block; the state itself
//! stays in [`super::App`].

use anyhow::Result;
use burin_tui_engine::{AcpClientTransport, RenderEvent};
use burin_tui_state::{AgentStatus, Overlay, ToolStatus};
use burin_tui_util::workspace_anchor;
use serde_json::Value;

use super::super::restore::{
    active_prompt_from_restore_result, mode_from_restore_result, session_id_from_restore_result,
};

// The state, the helper types, and the free functions these methods use
// all live in the parent module.
use super::*;

/// Preview on a replayed tool call that never recorded a result.
const INTERRUPTED_TOOL_CALL_PREVIEW: &str = "interrupted when the previous session ended";

fn session_load_event_matches_request(event: &RenderEvent, request_id: u64) -> bool {
    match event {
        RenderEvent::Response { id, .. } | RenderEvent::Error { id, .. } => {
            id.as_u64() == Some(request_id)
        }
        _ => false,
    }
}

fn session_recap_event_matches_request(event: &RenderEvent, request_id: u64) -> bool {
    session_load_event_matches_request(event, request_id)
}

impl App {
    /// Drop product state whose authority or meaning belongs to one session.
    pub(super) fn clear_session_scoped_product_state(&mut self) {
        self.unanswered_message_id = None;
        self.session_allowed_tools.clear();
        self.session_denied_tools.clear();
        self.pending_command_authorizations.clear();
        self.session_command_rules.clear();
        self.card_approvals.clear();
        // Command handles belong to the session being left.
        self.background_commands.clear();
        self.clear_review();
        self.plan_workspace = None;
        self.queued_plan_execution = None;
    }

    /// Ask Harn to load/attach a saved session. The app does not switch local
    /// session state until the matching JSON-RPC response lands.
    pub fn request_session_load(
        &mut self,
        transport: &dyn AcpClientTransport,
        session_id: &str,
        label: &str,
    ) -> Result<(), String> {
        if self.refuse_while_rewinding() {
            return Ok(());
        }
        self.request_session_load_with_anchor(transport, session_id, label, None)
    }

    pub fn request_session_load_with_anchor(
        &mut self,
        transport: &dyn AcpClientTransport,
        session_id: &str,
        label: &str,
        after_load_anchor: Option<workspace_anchor::WorkspaceAnchorCommand>,
    ) -> Result<(), String> {
        if self.pending_session_reset.is_some() {
            return Err("Finish clearing the current conversation before switching.".into());
        }
        if self.session_id.as_deref() == Some(session_id) {
            self.set_ui_notice(Some(format!("Session already active: {label}.")));
            return Ok(());
        }
        if !self.session_load_supported {
            self.set_ui_notice(Some(
                "This Harn runtime does not advertise loadSession; upgrade Harn to switch saved sessions."
                    .to_string(),
            ));
            return Ok(());
        }
        if self.turn_in_flight() {
            self.set_ui_notice(Some(
                "Cannot switch sessions while a turn is running.".to_string(),
            ));
            return Ok(());
        }
        if let Some(pending) = self.pending_session_load.as_ref() {
            self.set_ui_notice(Some(format!("Already loading session {}.", pending.label)));
            return Ok(());
        }
        if let Some(pending) = self.pending_session_recap_restore.as_ref() {
            self.set_ui_notice(Some(format!(
                "Already loading session {}.",
                pending.completion.label
            )));
            return Ok(());
        }
        if self.session_inputs.revision(session_inputs::now_ms()) != 0 {
            self.reset_session_inputs();
            self.sync_session_inputs(transport).map_err(|_| {
                burin_tui_util::localization::translate(
                    "Could not remove this session's secrets. Use /secrets retry before switching.",
                )
                .to_string()
            })?;
        }
        self.pending_session_load = Some(PendingSessionLoad {
            request_id: None,
            session_id: session_id.to_string(),
            label: label.to_string(),
            buffered_events: Vec::new(),
            after_load_anchor,
            parent_session_id: None,
        });
        self.set_ui_notice(Some(format!("Loading session {label}.")));
        self.request_queued_session_load(transport)
    }

    pub fn request_queued_session_load(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<(), String> {
        if self.input_sync_pending_or_failed() || !self.session_inputs_ready() {
            return Ok(());
        }
        let Some(pending) = self.pending_session_load.as_ref() else {
            return Ok(());
        };
        if pending.request_id.is_some() {
            return Ok(());
        }
        let session_id = pending.session_id.clone();
        if let Err(error) = self.unsubscribe_session_timeline(transport) {
            self.set_ui_notice_sticky(Some(error));
        }
        let mut params = burin_tui_engine::session_load_params_with_environment(
            &session_id,
            &self.project_root,
            &transport.session_environment_policy(),
        );
        // Keep file checkpoints on a loaded or forked conversation, as on a new one.
        if burin_tui_util::workspace_trust::allows_project_programs(self.project_root.as_ref()) {
            params["workspaceCheckpoint"] = serde_json::Value::Bool(true);
        }
        let response = transport.request(burin_tui_protocol::method::SESSION_LOAD, params);
        match response {
            Ok(id) => {
                self.pending_session_load.as_mut().unwrap().request_id = Some(id);
                Ok(())
            }
            Err(error) => {
                self.pending_session_load = None;
                Err(burin_tui_util::localized_format!(
                    "failed to request session load: {error}",
                    error = error
                ))
            }
        }
    }

    pub fn buffer_session_load_event_if_pending(&mut self, event: &RenderEvent) -> bool {
        if let Some(pending) = self.pending_session_load.as_mut() {
            if pending
                .request_id
                .is_some_and(|id| session_load_event_matches_request(event, id))
                || matches!(
                    event,
                    RenderEvent::Response { .. }
                        | RenderEvent::Error { .. }
                        | RenderEvent::HostRequest { .. }
                        | RenderEvent::EngineExited { .. }
                )
            {
                return false;
            }
            pending.buffered_events.push(event.clone());
            return true;
        }
        let Some(pending) = self.pending_session_recap_restore.as_mut() else {
            return false;
        };
        if pending
            .request_id
            .is_some_and(|request_id| session_recap_event_matches_request(event, request_id))
            || matches!(
                event,
                RenderEvent::Response { .. }
                    | RenderEvent::Error { .. }
                    | RenderEvent::HostRequest { .. }
                    | RenderEvent::EngineExited { .. }
            )
        {
            return false;
        }
        pending.completion.buffered_events.push(event.clone());
        true
    }

    pub fn begin_session_recap_restore(&mut self, completion: SessionLoadCompletion) {
        self.pending_session_recap_restore = Some(PendingSessionRecapRestore {
            request_id: None,
            completion,
        });
        self.set_ui_notice(Some("Restoring your conversation...".into()));
    }

    /// Query the Harn-owned recap after load. Buffered `session/update` replay
    /// remains only for runtimes older than Harn 0.10.120 or an unavailable
    /// recap. Delete this fallback when Burin's minimum runtime is newer than
    /// that compatibility floor.
    pub fn request_queued_session_recap_query(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<Option<SessionRecapRestoreResolution>, String> {
        let Some(pending) = self.pending_session_recap_restore.as_mut() else {
            return Ok(None);
        };
        if pending.request_id.is_some() {
            return Ok(None);
        }
        let session_id = pending.completion.session_id.clone();
        match transport.request(
            burin_tui_protocol::method::SESSION_RECAP_QUERY,
            burin_tui_protocol::session_recap_query_params(&session_id),
        ) {
            Ok(id) => {
                pending.request_id = Some(id);
                Ok(None)
            }
            Err(error) => {
                let pending = self
                    .pending_session_recap_restore
                    .take()
                    .expect("checked pending recap restore");
                Ok(Some(SessionRecapRestoreResolution::ReplayFallback {
                    completion: pending.completion,
                    reason: format!("recap request failed: {error}"),
                }))
            }
        }
    }

    pub fn handle_session_recap_response(
        &mut self,
        id: &Value,
        result: &Value,
    ) -> Option<SessionRecapRestoreResolution> {
        let request_id = id.as_u64()?;
        if self
            .pending_session_recap_restore
            .as_ref()
            .and_then(|pending| pending.request_id)
            != Some(request_id)
        {
            return None;
        }
        let pending = self
            .pending_session_recap_restore
            .take()
            .expect("checked pending recap restore");
        let expected_session_id = pending.completion.session_id.clone();
        let availability = match serde_json::from_value::<
            burin_tui_protocol::HarnSessionRecapAvailability,
        >(result.clone())
        {
            Ok(availability) => availability,
            Err(error) => {
                return Some(SessionRecapRestoreResolution::ReplayFallback {
                    completion: pending.completion,
                    reason: format!("invalid recap response: {error}"),
                });
            }
        };
        match availability {
            burin_tui_protocol::HarnSessionRecapAvailability::Available { snapshot }
                if snapshot.session_id == pending.completion.session_id =>
            {
                let mut stats = self.timeline.replace_from_session_recap(
                    &snapshot,
                    crate::core::actions::session_recap_tool_presentation,
                );
                for (message_id, event_id, checkpoint_id) in std::mem::take(&mut stats.prompt_rows)
                {
                    self.bind_restored_prompt(
                        message_id,
                        super::rewind::RewindAnchor::StoreEvent(event_id),
                        checkpoint_id,
                    );
                }
                Some(SessionRecapRestoreResolution::Projected {
                    session_id: pending.completion.session_id,
                    label: pending.completion.label,
                    active_prompt: pending.completion.active_prompt,
                    stats,
                })
            }
            burin_tui_protocol::HarnSessionRecapAvailability::Available { snapshot } => {
                Some(SessionRecapRestoreResolution::ReplayFallback {
                    completion: pending.completion,
                    reason: format!(
                        "recap session mismatch: expected {}, received {}",
                        expected_session_id, snapshot.session_id
                    ),
                })
            }
            burin_tui_protocol::HarnSessionRecapAvailability::Unavailable { reason } => {
                Some(SessionRecapRestoreResolution::ReplayFallback {
                    completion: pending.completion,
                    reason: format!("recap unavailable: {reason:?}"),
                })
            }
        }
    }

    pub fn handle_session_recap_error(
        &mut self,
        id: &Value,
        message: &str,
    ) -> Option<SessionRecapRestoreResolution> {
        let request_id = id.as_u64()?;
        if self
            .pending_session_recap_restore
            .as_ref()
            .and_then(|pending| pending.request_id)
            != Some(request_id)
        {
            return None;
        }
        let pending = self
            .pending_session_recap_restore
            .take()
            .expect("checked pending recap restore");
        Some(SessionRecapRestoreResolution::ReplayFallback {
            completion: pending.completion,
            reason: format!("recap method error: {message}"),
        })
    }

    pub fn complete_session_load(
        &mut self,
        id: &Value,
        result: &Value,
    ) -> Option<SessionLoadCompletion> {
        let request_id = id.as_u64()?;
        if self
            .pending_session_load
            .as_ref()
            .and_then(|pending| pending.request_id)
            != Some(request_id)
        {
            return None;
        }
        let pending = self
            .pending_session_load
            .take()
            .expect("checked pending session load");
        let loaded_session_id =
            session_id_from_restore_result(result).unwrap_or_else(|| pending.session_id.clone());
        let after_load_anchor = pending.after_load_anchor;
        let parent_session_id = pending.parent_session_id;
        self.adopt_loaded_session_snapshot(&loaded_session_id, result);
        if let Some(parent) = parent_session_id {
            self.parent_session_id = Some(parent);
        }
        self.initialize_session_persistence();
        if let Some(anchor) = after_load_anchor {
            self.queued_workspace_anchor_request = Some(anchor);
        }
        Some(SessionLoadCompletion {
            session_id: loaded_session_id,
            label: pending.label,
            buffered_events: pending.buffered_events,
            active_prompt: active_prompt_from_restore_result(result),
        })
    }

    pub fn fail_session_load(&mut self, id: &Value, code: i64, message: &str) -> bool {
        let Some(request_id) = id.as_u64() else {
            return false;
        };
        if self
            .pending_session_load
            .as_ref()
            .and_then(|pending| pending.request_id)
            != Some(request_id)
        {
            return false;
        }
        let pending = self
            .pending_session_load
            .take()
            .expect("checked pending session load");
        let notice = burin_tui_util::session_load_error::notice_for_load_failure(message);
        self.last_session_load_error = Some(format!(
            "session/load error [{code}]: {} (session {})",
            notice.protocol, pending.session_id
        ));
        if self.rewind_awaits_load_of(&pending.session_id) {
            self.rewind_fork_failed(&notice.user);
        } else {
            self.set_ui_notice(Some(notice.user));
        }
        true
    }

    pub fn remember_session_load_notice(
        &mut self,
        notice: burin_tui_util::session_load_error::SessionLoadNotice,
    ) {
        self.last_session_load_error = Some(notice.protocol);
        self.set_ui_notice(Some(notice.user));
    }

    /// Adopt a restored Harn session snapshot before applying its replay events.
    pub fn adopt_loaded_session_snapshot(&mut self, session_id: &str, result: &Value) {
        if self.session_id.as_deref() != Some(session_id) {
            self.reset_session_inputs();
            self.rewind.branches = None;
        }
        let spend_limits = self.runtime.spend_limits();
        // Harn stores its own mode, not the one Burin shows, so the chat never
        // opens in a looser mode than the person has on screen.
        let shown = self.runtime.mode();
        let mode = mode_from_restore_result(result).map_or(shown, |mode| shown.or_stricter(mode));
        self.session_id = Some(session_id.to_string());
        // The control endpoint advertises a session id and the shipped client
        // matches the caller's argument against it, so an endpoint left on the
        // previous session refuses a controller naming this one. Same reason
        // lineage is re-hydrated just below: a session switch must not leave a
        // stale identity behind.
        self.active_session_changed();
        // Re-hydrate lineage from the conversation artifact for THIS id so a
        // session switch cannot keep a stale parent from the prior session.
        // Callers that mint a continuation (fork / New-after-failed-Load) pin
        // `parent_session_id` after adopt.
        self.parent_session_id = burin_tui_util::conversation_store::read_parent_session_id(
            &self.project_root,
            session_id,
        );
        self.pending_model_config_change = None;
        self.cancelled_prompt_receipts.close_transport();
        self.take_turn_identity();
        self.forget_prompt_deliveries();
        self.ignore_late_turn_frames = false;
        self.stopped_tool_calls.clear();
        self.discard_deferred_conversation_command();
        self.approval = None;
        self.restore_draft_behind_question();
        self.clear_session_scoped_product_state();
        self.unanswered_message_id = result["unansweredMessageId"].as_str().map(str::to_owned);
        self.timeline.clear();
        self.follow_up_suggestions.clear();
        // One read of the session row serves both the recorded route and the
        // spend Harn has charged this session in earlier processes.
        let stored = burin_tui_util::session_catalog::describe_project_session(
            &self.project_root,
            session_id,
        )
        .ok()
        .flatten();
        if stored.is_some() {
            self.shown_chat_came_from_disk();
        }
        self.runtime.reset();
        self.runtime.set_spend_limits(spend_limits);
        if let Some(micros) = stored.as_ref().and_then(|entry| entry.cost_usd_micros) {
            self.runtime
                .adopt_prior_session_cost_usd(micros as f64 / 1_000_000.0);
        }
        self.runtime.set_mode(mode);
        self.transcript_cache.clear();
        self.scroll = FOLLOW_TRANSCRIPT_TAIL;
        self.clear_notices();
        // After `clear_notices`, so a recorded route this build can no longer
        // resolve still gets to say so. `pending_model_config_change` was
        // dropped above, so nothing in flight can land on top of this.
        self.restore_selected_model_for_session(stored.as_ref());
        self.reset_harn_timeline_for_active_session();
    }

    pub fn settle_loaded_session_replay(&mut self, active_prompt: bool) {
        if active_prompt {
            // The prompt is still running, so the background commands its
            // replay registered are live and stay tracked. The previous
            // session's commands were forgotten when this one was adopted.
            self.runtime.mark_running(None);
        } else {
            // A call replayed without its result was cut off when the previous
            // process died, and so was any background command no later call
            // settled. Nothing will ever finish either, so close them here
            // rather than leave a spinner that a later turn's end relabels as
            // its own failure (bc#9208). Close by row: an id resolves only
            // within the current turn, so closing an earlier turn's call by id
            // opened a second row named by that raw id.
            let interrupted: Vec<u64> = self
                .timeline
                .tool_calls()
                .filter(|entry| !entry.status.is_terminal())
                .map(|entry| entry.row_key)
                .collect();
            for row_key in interrupted {
                self.timeline.set_tool_row_state(
                    row_key,
                    ToolStatus::Interrupted,
                    Some(INTERRUPTED_TOOL_CALL_PREVIEW.to_string()),
                );
            }
            self.background_commands.clear();
            self.timeline.finish_streaming();
            self.runtime.set_status(AgentStatus::Idle);
            self.take_turn_identity();
        }
    }

    pub fn reset_harn_timeline_for_active_session(&mut self) {
        let Some(session_id) = self.session_id.clone() else {
            return;
        };
        self.harn_timeline.reset_for_session(session_id);
        self.pending_session_timeline_query_request_id = None;
        self.pending_session_timeline_subscribe_request_id = None;
        self.queued_session_timeline_query = true;
        self.queued_session_timeline_subscribe = false;
        if self.ui.overlay() == Overlay::Channels {
            self.refresh_channel_overlay();
        }
    }

    pub fn request_queued_session_timeline_query(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<(), String> {
        if !self.queued_session_timeline_query
            || self.pending_session_timeline_query_request_id.is_some()
        {
            return Ok(());
        }
        let Some(session_id) = self.session_id.as_deref() else {
            return Ok(());
        };
        let id = transport
            .request(
                burin_tui_protocol::method::SESSION_TIMELINE_QUERY,
                burin_tui_protocol::session_timeline_query_params(session_id),
            )
            .map_err(|error| {
                burin_tui_util::localized_format!(
                    "failed to request Harn timeline: {error}",
                    error = error
                )
            })?;
        self.pending_session_timeline_query_request_id = Some(id);
        self.queued_session_timeline_query = false;
        Ok(())
    }

    pub fn request_queued_session_timeline_subscribe(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<(), String> {
        if !self.queued_session_timeline_subscribe
            || self.pending_session_timeline_subscribe_request_id.is_some()
            || self.harn_timeline.subscription_id().is_some()
        {
            return Ok(());
        }
        let Some(session_id) = self.session_id.as_deref() else {
            return Ok(());
        };
        let subscription_id = session_timeline_subscription_id(session_id);
        let id = transport
            .request(
                burin_tui_protocol::method::SESSION_TIMELINE_SUBSCRIBE,
                burin_tui_protocol::session_timeline_subscribe_params(
                    session_id,
                    &subscription_id,
                    &self.harn_timeline.cursor_payload(),
                ),
            )
            .map_err(|error| {
                burin_tui_util::localized_format!(
                    "failed to subscribe to Harn timeline: {error}",
                    error = error
                )
            })?;
        self.harn_timeline.set_subscription_id(subscription_id);
        self.pending_session_timeline_subscribe_request_id = Some(id);
        self.queued_session_timeline_subscribe = false;
        Ok(())
    }

    pub fn unsubscribe_session_timeline(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<(), String> {
        let Some(subscription_id) = self.harn_timeline.subscription_id().map(str::to_string) else {
            return Ok(());
        };
        transport
            .request(
                burin_tui_protocol::method::SESSION_TIMELINE_UNSUBSCRIBE,
                burin_tui_protocol::session_timeline_unsubscribe_params(&subscription_id),
            )
            .map_err(|error| {
                burin_tui_util::localized_format!(
                    "failed to unsubscribe Harn timeline: {error}",
                    error = error
                )
            })?;
        self.harn_timeline.clear_subscription();
        Ok(())
    }

    pub fn handle_session_timeline_response(&mut self, id: &Value, result: &Value) -> bool {
        let Some(id) = id.as_u64() else {
            return false;
        };
        if self.pending_session_timeline_query_request_id == Some(id) {
            self.pending_session_timeline_query_request_id = None;
            match self.harn_timeline.replace_snapshot_value(result) {
                Ok(()) => {
                    self.queued_session_timeline_subscribe = true;
                    self.refresh_channel_overlay();
                }
                Err(error) => {
                    self.harn_timeline.record_error(error);
                    self.refresh_channel_overlay();
                }
            }
            return true;
        }
        if self.pending_session_timeline_subscribe_request_id == Some(id) {
            self.pending_session_timeline_subscribe_request_id = None;
            if let Some(subscription_id) = result.get("subscriptionId").and_then(Value::as_str) {
                self.harn_timeline.set_subscription_id(subscription_id);
            }
            return true;
        }
        false
    }

    pub fn handle_session_timeline_error(&mut self, id: &Value, message: &str) -> bool {
        let Some(id) = id.as_u64() else {
            return false;
        };
        if self.pending_session_timeline_query_request_id == Some(id) {
            self.pending_session_timeline_query_request_id = None;
            self.harn_timeline
                .record_error(format!("Harn timeline query failed: {message}"));
            self.refresh_channel_overlay();
            return true;
        }
        if self.pending_session_timeline_subscribe_request_id == Some(id) {
            self.pending_session_timeline_subscribe_request_id = None;
            self.harn_timeline.clear_subscription();
            self.harn_timeline
                .record_error(format!("Harn timeline subscribe failed: {message}"));
            return true;
        }
        false
    }

    pub fn apply_session_timeline_update(&mut self, params: &Value) -> bool {
        let Some((subscription_id, update)) = burin_tui_protocol::session_timeline_update(params)
        else {
            return false;
        };
        let Some(active_subscription_id) = self.harn_timeline.subscription_id() else {
            return false;
        };
        if active_subscription_id != subscription_id {
            return false;
        }
        match self.harn_timeline.apply_update_value(update) {
            Ok(()) => self.refresh_channel_overlay(),
            Err(error) => self.harn_timeline.record_error(error),
        }
        true
    }

    pub fn request_queued_fork_to_new_session_load(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<(), String> {
        let Some(handoff) = self.queued_fork_to_new_session_load.take() else {
            return Ok(());
        };
        if (handoff.rewind_prompt.is_some() && !self.composer.is_empty())
            || !handoff
                .parent_session_id
                .as_deref()
                .is_some_and(|source| self.fork_source_is_current(source))
        {
            self.rewind_fork_failed("The fork was created, but your current conversation or draft changed. Find the fork in /sessions.");
            return Ok(());
        }
        let label = handoff.session_id.clone();
        if let Err(error) = self.request_session_load_with_anchor(
            transport,
            &handoff.session_id,
            &label,
            handoff.reanchor,
        ) {
            self.rewind_fork_failed(&error);
            return Ok(());
        }
        let loading = self
            .pending_session_load
            .as_ref()
            .is_some_and(|pending| pending.session_id == handoff.session_id);
        if !loading {
            // The load was declined with a notice; a rewind waiting on it is over.
            if handoff.rewind_prompt.is_some() {
                self.rewind_fork_failed(
                    "The fork was created, but Burin could not open it. Find the fork in /sessions.",
                );
            }
            return Ok(());
        }
        if let Some(pending) = self.pending_session_load.as_mut() {
            pending.parent_session_id = handoff.parent_session_id;
            if let Some(prompt) = handoff.rewind_prompt {
                self.finish_rewind_fork(handoff.session_id, prompt);
            }
        }
        Ok(())
    }

    pub fn request_queued_workspace_anchor_request(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<(), String> {
        let Some(request) = self.queued_workspace_anchor_request.take() else {
            return Ok(());
        };
        let Some(session_id) = self.session_id.clone() else {
            self.queued_workspace_anchor_request = Some(request);
            return Err("No active session yet - engine still starting.".to_string());
        };
        if self.turn_in_flight()
            && !matches!(request, workspace_anchor::WorkspaceAnchorCommand::Roots)
        {
            self.queued_workspace_anchor_request = Some(request);
            return Err(burin_tui_util::localization::translate(
                "Cannot mutate workspace anchors while a turn is running.",
            )
            .to_string());
        }
        let method = workspace_anchor_method(&request);
        let params = request.acp_params(&session_id);
        let request_id = transport.request(method, params).map_err(|error| {
            burin_tui_util::localized_format!("Could not reach the engine: {error}", error = error)
        })?;
        let notice = request.loading_notice();
        self.track_command_response(request_id, PendingCommandResponse::WorkspaceAnchor(request));
        self.set_ui_notice(Some(notice));
        Ok(())
    }

    /// Prove at session open that this project root can persist conversation
    /// artifacts, then idempotently establish the snapshot + stream seed before
    /// any prompt settles. On failure raise a LOUD sticky status notice within
    /// seconds so the user knows the session cannot be saved — instead of
    /// silently losing the corpus (bc#4480/#4488/#5344). Best-effort; never
    /// blocks session open.
    pub fn initialize_session_persistence(&mut self) {
        let result = burin_tui_util::conversation_store::conversation_persistence_selftest(
            &self.project_root,
        )
        .map_err(|reason| (ConversationPersistenceFailureStage::StartupProbe, reason))
        .and_then(|()| {
            let Some(session_id) = self.session_id.as_deref() else {
                return Ok(());
            };
            let selected = self.host_session_controls.selected_model();
            let seed = burin_tui_util::conversation_store::InteractiveConversationSeed {
                session_id,
                parent_session_id: self.parent_session_id.as_deref(),
                title: None,
                provider: &selected.provider,
                model: &selected.model,
                source: "tui",
            };
            burin_tui_util::conversation_store::persist_interactive_session_open(
                &self.project_root,
                &seed,
            )
            .map(|_| ())
            .map_err(|error| {
                (
                    ConversationPersistenceFailureStage::SessionSeed,
                    error.to_string(),
                )
            })
        });
        match result {
            Ok(()) => self.persistence_state = ConversationPersistenceState::Healthy,
            Err((stage, reason)) => {
                self.persistence_state = ConversationPersistenceState::Failed {
                    stage,
                    reason: reason.clone(),
                };
                // The startup notice already names a linked folder.
                if burin_tui_util::burin_dir::linked_folder(&self.project_root, "conversations")
                    .is_none()
                {
                    self.set_app_notice(format!("This project can't save conversations: {reason}"));
                }
            }
        }
    }
}

impl App {
    pub(in crate::core) fn apply_session_recap_restore_resolution(
        &mut self,
        resolution: SessionRecapRestoreResolution,
    ) {
        match resolution {
            SessionRecapRestoreResolution::Projected {
                session_id,
                label,
                active_prompt,
                stats,
            } => {
                self.settle_loaded_session_replay(active_prompt);
                self.record_startup_diagnostics([format!(
                    "Loaded session {label} ({session_id}) from Harn recap: {} turns, {} messages, {} tools.",
                    stats.turns, stats.messages, stats.tools
                )]);
                let has_history =
                    stats.turns > 0 || stats.messages > 0 || stats.tools > 0 || stats.notices > 0;
                self.set_ui_notice(has_history.then(|| "Session restored.".into()));
                self.refresh_branches();
                self.announce_rewind_after_load(&session_id);
                self.surface_unconfirmed_restore();
            }
            SessionRecapRestoreResolution::ReplayFallback { completion, reason } => {
                for buffered in completion.buffered_events {
                    crate::core::events::apply_render_event(self, &buffered);
                }
                self.settle_loaded_session_replay(completion.active_prompt);
                self.timeline.discard_tool_timings();
                self.record_startup_diagnostics([format!(
                    "Loaded session {} ({}) using compatibility replay: {reason}.",
                    completion.label, completion.session_id
                )]);
                self.set_ui_notice(Some("Session restored with limited history.".into()));
                self.refresh_branches();
                self.announce_rewind_after_load(&completion.session_id);
                self.surface_unconfirmed_restore();
            }
        }
    }
}
