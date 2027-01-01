use std::collections::HashSet;

use anyhow::Result;
use burin_tui_engine::{AcpClientTransport, RenderEvent};
use burin_tui_protocol::{
    tool_call_not_dispatched, ACPArtifactUpdateMetaHarn, ACPTypedSessionUpdate,
    HarnAgentTerminalKind, HarnExtensionPayload, HarnPromptErrorData, HarnTurnState, ReviewPhase,
    ReviewStage, ToolCallLifecycle,
};
use burin_tui_render::{spend::stop_card_request, ApprovalState};
use burin_tui_session_core::BudgetCeilingFacts;
use burin_tui_session_core::{
    assistant_text_for_turn, classify_prompt_error, incomplete_reason_summary,
    inference_refusal_summary, normalize_pipeline_log_level, pipeline_log_needs_attention,
    policy_stop_summary, tool_call_dedup_key, AbandonmentEvidence, DeliveryOutcome,
    PolicyStopSurface, Reduction, StopEvidence, TerminalStop, TurnAnswerState, TurnStopClass,
};
use burin_tui_state::{AgentStatus, DraftState, MessageRole, StatusNotice, ToolStatus};
use burin_tui_util::{
    conversation_store::{persist_interactive_turn, ConversationMetadata, ConversationPipelineLog},
    secret_redaction::redact_secrets_in_text,
    usage_store::{
        append_project_record, cache_supported_from_event, current_epoch_ms,
        project_usage_store_path, UsageRecord, UsageTotals,
    },
};
use serde_json::Value;

use super::actions::{
    record_tool_input_preview, tool_output_preview, tool_output_progress_preview,
};
use super::errors::{
    engine_exit_notice, turn_error_notice_for_prompt_failure_with_completed_commands,
};
use super::followups::{generate_follow_up_suggestions, turn_convergence_notice};
use super::lifecycle::stopped_tool_call_preview;
use super::turn_notices::{
    cancelled_turn_edit_recovery_notice, escalation_receipt_notice,
    failed_turn_edit_recovery_notice, guidance_protection_notice, guidance_resolution_notice,
    loop_stuck_notice, review_notice, stance_transition_notice, string_path,
};
use super::{
    App, ApprovalReplyKind, ConversationPersistenceFailureStage, ConversationPersistenceState,
    PendingApproval, PendingMcpAuth, SubagentWorkerUpdate,
};

/// Project Harn's decoded tool-call lifecycle onto the timeline's render
/// status. The wire vocabulary itself is decoded once in the protocol crate.
fn tool_status_from_wire(status: &str) -> ToolStatus {
    match ToolCallLifecycle::from_wire(status) {
        ToolCallLifecycle::Completed => ToolStatus::Ok,
        ToolCallLifecycle::Failed => ToolStatus::Error,
        ToolCallLifecycle::ParseAborted => ToolStatus::ParseAborted,
        ToolCallLifecycle::Running => ToolStatus::Running,
        ToolCallLifecycle::Pending => ToolStatus::Pending,
    }
}

/// Frames that only make sense while a prompt turn is active. After local
/// cancel/clear these must be dropped so they cannot call `mark_running` and
/// restart the Working elapsed clock.
fn is_stale_turn_frame(event: &RenderEvent) -> bool {
    matches!(
        event,
        RenderEvent::AgentMessageChunk { .. }
            | RenderEvent::AgentThoughtChunk { .. }
            | RenderEvent::ToolCall { .. }
            | RenderEvent::ToolCallUpdate { .. }
            | RenderEvent::Plan { .. }
            | RenderEvent::SkillActivated { .. }
            | RenderEvent::SkillDeactivated { .. }
            | RenderEvent::SkillScopeTools { .. }
            | RenderEvent::StanceTransition { .. }
            | RenderEvent::WorkerUpdate { .. }
    )
}

/// Harn's terminal update for a call the interrupt closed as stopped. It is
/// the only late frame that says what that call did, so the quarantine keeps
/// it; anything else from the stopped turn stays out.
fn is_stopped_call_outcome(app: &App, event: &RenderEvent) -> bool {
    let RenderEvent::ToolCallUpdate {
        tool_call_id,
        status,
        ..
    } = event
    else {
        return false;
    };
    tool_status_from_wire(status).is_terminal()
        && app
            .stopped_tool_calls
            .contains(burin_tui_session_core::tool_call_dedup_key(tool_call_id))
}

fn tool_phase_label(app: &App, tool_call_id: &str, tool_name: Option<&str>) -> String {
    tool_name
        .filter(|name| !name.is_empty())
        .or_else(|| {
            app.timeline
                .tool_call(tool_call_id)
                .map(|entry| entry.name.as_str())
        })
        .unwrap_or(tool_call_id)
        .to_string()
}

fn set_error_with_status(
    app: &mut App,
    transcript_message: impl Into<String>,
    status_message: impl Into<String>,
) {
    app.timeline.push_error_notice(transcript_message.into());
    app.ui
        .set_notice(Some(StatusNotice::sticky(status_message.into())));
}

/// Render an agent-emitted chart / diagram / table (harn#2729) on the
/// line-oriented timeline: the Harn-supplied degraded `fallback` text, labelled
/// by the artifact's title or kind. The live spec is for the GUI.
fn apply_artifact_fallback(app: &mut App, artifact: &ACPArtifactUpdateMetaHarn) {
    let label = artifact
        .title
        .as_deref()
        .filter(|title| !title.is_empty())
        .or(artifact.kind.as_deref())
        .unwrap_or(burin_tui_util::localization::translate("artifact"));
    let fallback = artifact
        .fallback
        .as_deref()
        .unwrap_or("(no preview available)");
    app.timeline.push_notice(burin_tui_util::localized_format!(
        "Artifact ({label}):\n{fallback}",
        fallback = fallback,
        label = label
    ));
}

/// Surface a Harn extension that failed its own contract. Rendering it anyway
/// would show a worker, skill, or artifact with an identity Harn never
/// supplied; dropping it would hide a protocol defect. The code keys the
/// notice so diagnostics can count it.
fn apply_refused_session_update(app: &mut App, kind: &str, reason: &str) {
    app.timeline.push_coded_notice(
        format!("Harn sent a `{kind}` update that does not match its published contract: {reason}"),
        "harn-session-update-contract",
    );
}

/// Apply one decoded [`RenderEvent`] to the app stores. Pure state mutation
/// (no I/O); the host-request answering + re-render scheduling happen in the
/// loop around this. Returns `true` when the turn reached a terminal state
/// (the active prompt's response/error landed, or the engine exited) so the
/// caller can flip the runtime back to idle.
pub fn apply_render_event(app: &mut App, event: &RenderEvent) -> bool {
    if app.handle_session_input_event(event) {
        return false;
    }
    if app.buffer_session_load_event_if_pending(event) {
        return false;
    }

    // A settled old prompt owns only its receipt, never the live accumulator
    // or its late-frame quarantine, even after a new turn has started.
    let settled_cancelled_prompt = match event {
        RenderEvent::Response { id, result } => id
            .as_u64()
            .is_some_and(|id| app.cancelled_prompt_receipts.accept_response(id, result)),
        RenderEvent::Error { id, .. } => id
            .as_u64()
            .is_some_and(|id| app.cancelled_prompt_receipts.accept_error(id)),
        _ => false,
    };
    if settled_cancelled_prompt {
        return false;
    }

    // Esc/`/cancel`/`/clear` quarantine turn-scoped frames until a new turn or
    // session resets the binding. A plain idle app still accepts
    // replay frames, so session restore and event-reducer callers remain valid.
    if app.ignore_late_turn_frames {
        match event {
            RenderEvent::EngineExited { .. } => app.ignore_late_turn_frames = false,
            _ if is_stopped_call_outcome(app, event) => {}
            _ if is_stale_turn_frame(event) => return false,
            _ => {}
        }
    }

    // Single-source the per-turn reduction (burin#3754 PR4): fold EVERY decoded
    // event into the shared `TurnAccumulator` before the presenter renders, so
    // the interactive surface computes the same reduced quantities (usage
    // running-totals, the tool-call ledger, TTFT, iteration counts, the
    // escalation receipt, stance/skill state) that the headless driver does. The
    // accumulator's sole caller-facing signal is a top-level `budget_exhausted`;
    // it drives the SAME blocking stop-card path the fold used to hand-roll, now
    // with the headless sub-agent filter (a nested `sub_agent`/dispatch child's
    // exhaustion no longer aborts the parent turn). The presenter below reads the
    // reduced usage totals off the accumulator instead of re-parsing the frame.
    app.turn_acc
        .observe_runtime_reply(app.turn_final_reply.as_ref());
    let elapsed_ms = app.turn_elapsed_ms();
    match app.turn_acc.apply(event.clone(), elapsed_ms) {
        Reduction::BudgetExhausted(status) => {
            apply_budget_stop(
                app,
                BudgetCeilingFacts {
                    kind: status.limit.or(status.kind),
                    max_iterations: status.max_iterations,
                    limit_value: status.limit_value.as_ref().and_then(|n| n.as_f64()),
                    spent_usd: status.session_cost_usd.or(status.cost_usd),
                    wall_clock_ms: status.wall_clock_ms,
                },
            );
        }
        Reduction::ToolPermissionActivity { activity } => {
            match burin_tui_external_actions::Ledger::open_default()
                .and_then(|ledger| ledger.record_permission(&activity))
            {
                Ok(_) => {}
                Err(error) => app.set_ui_notice_sticky(Some(format!(
                    "Activity history could not record a permission decision: {error}"
                ))),
            }
        }
        Reduction::Absorbed => {}
    }

    match event {
        RenderEvent::AgentMessageChunk { text, .. } => {
            apply_cumulative_visible_text(app, text);
            false
        }
        RenderEvent::ReplayedUserMessage {
            text,
            history_source_event_id,
            ..
        } => {
            // A resumed conversation replays each saved prompt ahead of its
            // answer. Close the previous answer so this turn's replayed text
            // starts a new segment, then draw the prompt as the submit would.
            app.timeline.finish_streaming();
            app.timeline.begin_turn();
            let message_id = app.timeline.append_message(MessageRole::User, text.clone());
            if let Some(source_event_id) = history_source_event_id {
                app.bind_restored_prompt(
                    message_id,
                    super::app::rewind::RewindAnchor::HistoryId(source_event_id.clone()),
                    None,
                );
            }
            false
        }
        RenderEvent::UserMessageAnchor {
            message_id,
            history_source_event_id,
            ..
        } => {
            app.bind_user_message_anchor(message_id.as_deref(), history_source_event_id.clone());
            false
        }
        RenderEvent::AgentThoughtChunk { .. } => {
            // Reasoning previews never enter the transcript buffer (matching the
            // TS dispatcher, which routes them to a ThinkingIndicator only).
            false
        }
        RenderEvent::ToolCall {
            tool_call_id,
            tool_name,
            raw_input,
            ..
        } => {
            // §B (burin#2244): key the interactive timeline by the shared
            // deduped id so a call's `tool-`-prefixed streaming announcement and
            // its bare-provider-id execution land on ONE timeline entry. The
            // headless surface already dedups via the same
            // `session_core::tool_call_dedup_key`; this single-sources the policy
            // and closes the drift where interactive keyed by the RAW id.
            let tool_call_id = burin_tui_session_core::tool_call_dedup_key(tool_call_id);
            app.timeline.begin_tool_call(tool_call_id, tool_name);
            // Claim an authorization granted before this row existed. The
            // `host/call` consent path answers the host and returns long
            // before the row is created, so the grant waits by command text
            // rather than being written to an id that does not exist yet.
            if let Some(command) = raw_input
                .as_ref()
                .and_then(|input| input.get("command"))
                .and_then(serde_json::Value::as_str)
                .map(str::trim)
                .filter(|command| !command.is_empty())
            {
                if let Some(authorization) = app.pending_command_authorizations.remove(command) {
                    app.timeline
                        .authorize_tool_call(tool_call_id, authorization);
                }
            }
            if let Some(input) = raw_input {
                record_tool_input_preview(app, tool_call_id, tool_name, input, |_| None);
            }
            app.runtime.mark_running(Some(tool_name.as_str()));
            false
        }
        RenderEvent::ToolCallUpdate {
            tool_call_id,
            tool_name,
            status,
            raw_input,
            raw_output,
            error_category,
            mutation_status,
            ..
        } => {
            // §B (burin#2244): same deduped keying as the `ToolCall` arm so the
            // execution update promotes the SAME entry the announcement began.
            let tool_call_id = burin_tui_session_core::tool_call_dedup_key(tool_call_id);
            let mapped = tool_status_from_wire(status);
            if mapped.is_terminal() {
                app.release_card_approval(tool_call_id);
            }
            if let Some(name) = tool_name.as_deref() {
                app.timeline.set_tool_name(tool_call_id, name);
            }
            if let Some(input) = raw_input {
                let tool_name = app
                    .timeline
                    .tool_call(tool_call_id)
                    .map(|entry| entry.name.clone())
                    .unwrap_or_else(|| tool_call_id.to_string());
                record_tool_input_preview(app, tool_call_id, &tool_name, input, |_| None);
            }
            let phase = tool_phase_label(app, tool_call_id, tool_name.as_deref());
            // Harn reports a call it batched past the running phase as
            // `failed`, but it never ran. Showing it as `Edit failed` told the
            // reader an edit failed when its re-proposal had already landed.
            if mapped.is_terminal() && tool_call_not_dispatched(raw_output.as_ref()) {
                app.overlay_data.review.drop_candidate(tool_call_id);
                app.timeline.discard_undispatched_tool_call(tool_call_id);
                app.runtime.set_running_phase(None);
                return false;
            }
            if mapped.is_terminal() {
                let census = burin_tui_protocol::command_census(raw_output.as_ref());
                let is_command = app
                    .timeline
                    .tool_call(tool_call_id)
                    .is_some_and(|entry| matches!(entry.name.as_str(), "run" | "verify"));
                if census.is_some() || is_command {
                    app.overlay_data.review.record_command_census(census);
                }
            }
            // A call the person stopped that Harn then reports cut off did not
            // fail: its typed mutation status is what the row may say about the
            // workspace. One that completed, or that failed with a cause of its
            // own, falls through and reads as what it was. No category names no
            // cause, so it stays stopped.
            let was_stopped = mapped.is_terminal() && app.stopped_tool_calls.remove(tool_call_id);
            let cut_off = error_category.is_none()
                || burin_tui_protocol::error_category_is_stop_cutoff(error_category.as_deref());
            if was_stopped && mapped != ToolStatus::Ok && cut_off {
                // An edit Harn reports applied is on disk, so it is reviewable
                // like a completed one; anything else never reached the pane.
                if *mutation_status == Some(burin_tui_protocol::ToolMutationStatus::Applied) {
                    app.overlay_data.review.commit_candidate(tool_call_id);
                } else {
                    app.overlay_data.review.drop_candidate(tool_call_id);
                }
                app.timeline.finish_tool_call(
                    tool_call_id,
                    ToolStatus::Interrupted,
                    Some(stopped_tool_call_preview(*mutation_status).to_string()),
                );
                return false;
            }
            if mapped.is_terminal() {
                let output = raw_output.as_ref().map(|raw| {
                    let (display_tool_name, input_preview) = app
                        .timeline
                        .tool_call(tool_call_id)
                        .map(|entry| (entry.name.clone(), entry.input_preview.clone()))
                        .unwrap_or_else(|| (tool_name.clone().unwrap_or_default(), None));
                    tool_output_preview(
                        &app.project_root,
                        app.tool_result_spool_threshold_bytes,
                        tool_call_id,
                        &display_tool_name,
                        raw_input.as_ref(),
                        input_preview.as_deref(),
                        raw,
                    )
                });
                // A `run` whose command failed is a successful tool call by the
                // wire contract — the tool did its job — so the entry's own
                // success comes from the producer's typed command status, not
                // from the lifecycle status alone.
                let mapped = if mapped == ToolStatus::Ok
                    && output
                        .as_ref()
                        .is_some_and(|preview| preview.reports_failure)
                {
                    ToolStatus::Error
                } else {
                    mapped
                };
                // Review pane (#2218): a successful edit stages its diff for
                // post-turn review; a failed/aborted one never reaches it.
                if mapped == ToolStatus::Ok {
                    app.overlay_data.review.commit_candidate(tool_call_id);
                } else {
                    app.overlay_data.review.drop_candidate(tool_call_id);
                }
                let output_preview = output.as_ref().map(|preview| preview.summary.clone());
                app.timeline
                    .finish_tool_call(tool_call_id, mapped, output_preview.clone());
                if let Some(raw) = raw_output.as_ref() {
                    if crate::core::background_commands::settle_finished_call(
                        app,
                        tool_call_id,
                        raw,
                        mapped,
                        output_preview.as_deref(),
                    ) {
                        return false;
                    }
                }
                if mapped != ToolStatus::ParseAborted {
                    if let Some(preview) = &output {
                        app.timeline
                            .set_tool_output_line_count(tool_call_id, preview.line_count);
                    }
                    if let Some(spool) = output.as_ref().and_then(|preview| preview.spool.clone()) {
                        app.timeline.set_tool_output_spool(tool_call_id, spool);
                    }
                    app.runtime.record_tool_call();
                }
                if let Some(error) = output.and_then(|preview| preview.spool_error) {
                    app.set_ui_notice_sticky(Some(error));
                }
                app.runtime.set_running_phase(None);
            } else {
                app.timeline.update_tool_status(tool_call_id, mapped);
                if let Some(preview) = raw_output
                    .as_ref()
                    .map(|raw| {
                        let (display_tool_name, input_preview) = app
                            .timeline
                            .tool_call(tool_call_id)
                            .map(|entry| (entry.name.clone(), entry.input_preview.clone()))
                            .unwrap_or_else(|| (tool_name.clone().unwrap_or_default(), None));
                        tool_output_progress_preview(
                            &display_tool_name,
                            raw_input.as_ref(),
                            input_preview.as_deref(),
                            raw,
                        )
                    })
                    .filter(|preview| !preview.trim().is_empty())
                {
                    app.timeline.set_tool_output_preview(tool_call_id, preview);
                }
                app.runtime.mark_running(Some(&phase));
            }
            false
        }
        RenderEvent::Plan {
            session_id,
            document,
            ..
        } => {
            app.record_plan_document(session_id, document.as_ref());
            app.runtime.mark_running(Some("plan"));
            false
        }
        RenderEvent::WorkerUpdate {
            session_id,
            handle,
            name,
            task,
            mode,
            event,
            status,
            metadata,
            audit,
        } => {
            app.apply_subagent_worker_update(SubagentWorkerUpdate {
                session_id: session_id.clone(),
                handle: handle.clone(),
                name: name.clone(),
                task: task.clone(),
                mode: mode.clone(),
                event: event.clone(),
                status: status.clone(),
                metadata: metadata.clone(),
                audit: audit.clone(),
            });
            false
        }
        RenderEvent::SkillActivated {
            name,
            iteration,
            reason,
            ..
        } => {
            app.activate_skill(name.clone(), *iteration, reason.clone());
            app.runtime.mark_running(Some("skill"));
            false
        }
        RenderEvent::SkillDeactivated { name, .. } => {
            app.deactivate_skill(name);
            false
        }
        RenderEvent::SkillScopeTools {
            name,
            allowed_tools,
            ..
        } => {
            app.scope_skill_tools(name.clone(), allowed_tools.clone());
            false
        }
        RenderEvent::StanceTransition {
            phase,
            escape_tool,
            allowed_tools,
            justification,
            consent,
            reason,
            ..
        } => {
            app.timeline.push_notice(stance_transition_notice(
                phase,
                escape_tool,
                allowed_tools,
                justification.as_deref(),
                consent.as_deref(),
                reason.as_deref(),
            ));
            app.runtime.mark_running(Some("read-only stance"));
            false
        }
        RenderEvent::PipelineLog {
            level,
            message,
            fields,
            ..
        } => {
            if pipeline_log_needs_attention(level) && !message.trim().is_empty() {
                let text = format!(
                    "[{}] {}",
                    normalize_pipeline_log_level(level),
                    redact_secrets_in_text(message),
                );
                // Harn stamps the diagnostic code in `fields.code`. Read it
                // there rather than off the front of the message: the code is
                // the structured field, the message is prose.
                match fields
                    .as_ref()
                    .and_then(|fields| fields.get("code"))
                    .and_then(Value::as_str)
                    .filter(|code| !code.is_empty())
                {
                    Some(code) => {
                        app.record_startup_diagnostics([text.clone()]);
                        app.timeline.push_coded_notice(text, code);
                    }
                    None => app.timeline.push_notice(text),
                }
            }
            false
        }
        RenderEvent::SessionUpdateOther {
            kind,
            update,
            payload,
            ..
        } => {
            // The return value means "the turn reached a terminal state", not
            // "redraw", so every arm here stays `false`: these updates land
            // mid-turn and the turn continues.
            match payload {
                // harn streams an LLM call's visible text as `call_progress`
                // updates (vendor extension). Each carries the call's whole
                // visible text, which replaces that call's segment: the delta
                // restates the text when a sentinel is stripped, so appending
                // deltas repeated the reply. It is deliberately not a typed
                // extension.
                HarnExtensionPayload::Unmodeled if kind == "call_progress" => {
                    apply_call_progress(app, update);
                }
                HarnExtensionPayload::Unmodeled => {}
                HarnExtensionPayload::Refused(reason) => {
                    apply_refused_session_update(app, kind, reason);
                }
                HarnExtensionPayload::Typed(typed) => match typed.as_ref() {
                    ACPTypedSessionUpdate::Artifact(artifact) => {
                        apply_artifact_fallback(app, &artifact.meta.harn);
                    }
                    ACPTypedSessionUpdate::TranscriptCompacted(compacted) => {
                        apply_transcript_compacted_notice(app, &compacted.meta.harn);
                    }
                    ACPTypedSessionUpdate::InferenceSpeed(speed) => {
                        app.runtime.record_inference_speed(speed.meta.harn.clone());
                    }
                    _ => {}
                },
            }
            false
        }
        RenderEvent::Response { id, result } => {
            if app.handle_session_reset_response(id, result) {
                return false;
            }
            if app.handle_model_config_response(id) {
                return false;
            }
            if let Some(completed) = app.complete_session_load(id, result) {
                app.begin_session_recap_restore(completed);
                return false;
            }
            if let Some(resolution) = app.handle_session_recap_response(id, result) {
                app.apply_session_recap_restore_resolution(resolution);
                return false;
            }
            if let Some((pending, outcome)) = app.prompt_deliveries.settle_response(id, result) {
                // Harn answers a delivery with its turn's result only when that
                // turn ended before the message got in; no idle update follows.
                let ends_turn =
                    app.harn_opened_turn.is_some() && outcome == DeliveryOutcome::NotInserted;
                app.settle_delivery(pending, outcome);
                if ends_turn {
                    settle_prompt_result(app, result);
                }
                return ends_turn;
            }
            if app.handle_command_response(id, result) {
                return false;
            }
            if app.handle_mcp_response(id, result) {
                return false;
            }
            if app.handle_session_timeline_response(id, result) {
                return false;
            }
            if app
                .active_prompt_id
                .is_some_and(|active| id.as_u64() == Some(active))
            {
                settle_prompt_result(app, result);
                true
            } else {
                false
            }
        }
        RenderEvent::Error {
            id,
            code,
            message,
            data,
            ..
        } => {
            if app.handle_session_reset_error(id) {
                return false;
            }
            if app.handle_model_config_error(id, message) {
                return false;
            }
            if app.fail_session_load(id, *code, message) {
                return false;
            }
            if let Some(resolution) = app.handle_session_recap_error(id, message) {
                app.apply_session_recap_restore_resolution(resolution);
                return false;
            }
            if let Some((pending, outcome)) =
                app.prompt_deliveries
                    .settle_error(id, *code, message, data.as_ref())
            {
                // The same, for a turn that failed before its message got in.
                let ends_turn = app.harn_opened_turn == Some(Some(pending.request_id))
                    && matches!(outcome, DeliveryOutcome::Refused { .. });
                app.settle_delivery(pending, outcome);
                if ends_turn {
                    settle_prompt_error(app, message, data.as_ref());
                }
                return ends_turn;
            }
            if app.handle_command_error(id, message, data.as_ref()) {
                return false;
            }
            if app.handle_mcp_error(id, message) {
                return false;
            }
            if app.handle_session_timeline_error(id, message) {
                return false;
            }
            if app
                .active_prompt_id
                .is_some_and(|active| id.as_u64() == Some(active))
            {
                settle_prompt_error(app, message, data.as_ref());
                true
            } else {
                false
            }
        }
        RenderEvent::TurnState { session_id, state } => {
            if app.session_id.as_deref() != Some(session_id.as_str()) {
                return false;
            }
            match state {
                HarnTurnState::Running => {
                    if !app.is_turn_active() {
                        app.begin_harn_opened_turn();
                    }
                    false
                }
                HarnTurnState::Idle { result } if app.harn_opened_turn.is_some() => {
                    settle_prompt_result(app, result);
                    true
                }
                HarnTurnState::Failed { message, data, .. } if app.harn_opened_turn.is_some() => {
                    settle_prompt_error(app, message, data.as_ref());
                    true
                }
                // The end of a turn this client already settled locally.
                HarnTurnState::Idle { .. } | HarnTurnState::Failed { .. } => false,
            }
        }
        RenderEvent::EngineExited { reason } => {
            app.fail_session_reset_on_engine_exit();
            app.cancelled_prompt_receipts.close_transport();
            app.forget_prompt_deliveries();
            app.waiting_approvals.clear();
            let notice = engine_exit_notice(reason.as_deref());
            set_error_with_status(app, notice.transcript, notice.status);
            finish_turn(
                app,
                TurnOutcome::Failed {
                    error: reason
                        .clone()
                        .unwrap_or_else(|| "engine exited".to_string()),
                    terminal_class: TurnStopClass::GenericThrow,
                },
            );
            true
        }
        RenderEvent::Notification { method, params } => {
            // harn streams its `AgentEvent` taxonomy as `_harn/agentEvent`
            // notifications. Two kinds drive the spend-limit UX (burin#1480):
            // `iteration_end` carries harn's cumulative session totals (the
            // single-source live-spend signal the HUD renders), and
            // `budget_exhausted` fires the blocking stop card. Both are
            // harn-computed/enforced; the client only adopts + renders them.
            if method == burin_tui_protocol::method::HARN_AGENT_EVENT {
                apply_agent_event(app, params);
            } else if method == burin_tui_protocol::method::SESSION_TIMELINE_UPDATE {
                app.apply_session_timeline_update(params);
            } else if method == burin_tui_protocol::method::GITHUB_LOGIN_USED {
                app.timeline
                    .push_notice(burin_tui_util::localization::translate(
                        "GitHub access used your gh login",
                    ));
            }
            false
        }
        // Unparseable frames + host requests: no state change here.
        RenderEvent::Other(_) | RenderEvent::HostRequest { .. } => false,
    }
}

fn completed_run_command_count(app: &App) -> u64 {
    let mut completed = HashSet::new();
    for event in &app.turn_acc.tool_call_events {
        if event.tool_name == "run"
            && matches!(
                event.status.trim().to_ascii_lowercase().as_str(),
                "completed" | "failed"
            )
        {
            completed.insert(tool_call_dedup_key(&event.tool_call_id));
        }
    }
    completed.len() as u64
}

/// Ensure the turn's authoritative `runtime.set_result` reply is visible
/// (burin#3762 + harn-linked TUI smoke).
///
/// Two cases must land the reply in the transcript:
/// 1. Response-only turns streamed no visible deltas — fill the empty bubble.
/// 2. Turns streamed narration/logs that differ from `set_result` (common under
///    `mode/auto.harn`, which emits pipeline log JSON as assistant-visible
///    chunks before the final user-facing reply). Headless keeps those as a
///    separate assistant message via `assistant_messages_for_turn`; interactive
///    appends the distinct final text into the current bubble so the reply sits
///    at the chronological end of the turn. Combined with word-wrap-accurate
///    max-scroll and sticking to the bottom on turn complete, the marker stays
///    reachable after page-down navigation through long AUTO obs-log spam.
///
/// When streamed text already equals the final reply, stay dormant so a fully
/// streamed answer is never double-appended.
fn render_final_reply_fallback_if_empty(app: &mut App) {
    let streamed = app.timeline.streaming_visible_text().to_string();
    let final_text = assistant_text_for_turn("", app.turn_final_reply.as_ref());
    // Already on screen: the whole stream, or the last call's segment (a
    // wrap-up reply streams as its own segment and is also the final result).
    // A reply that is only the tail of a longer sentence is not on screen as a
    // reply: "I will say Done." does not show the answer "Done." (bc#9801).
    let last_segment = app
        .timeline
        .last_assistant_segment_text()
        .unwrap_or_default();
    if !burin_tui_session_core::final_reply_needs_append(&streamed, Some(last_segment), &final_text)
    {
        return;
    }
    if streamed.trim().is_empty() {
        apply_cumulative_visible_text(app, &final_text);
        return;
    }
    // `set_streaming_text` appends when the new value extends the previous
    // cumulative string — exactly the streamed + reply shape we want here.
    apply_cumulative_visible_text(app, &format!("{streamed}\n\n{final_text}"));
}

/// Apply a decoded `_harn/agentEvent` notification's presenter side effects.
/// `iteration_end` adopts the shared reducer's normalized turn token/cache
/// totals plus Harn's cumulative cost into the runtime HUD; other kinds surface notices,
/// skills, and MCP/pace cues. `budget_exhausted` is handled up front off the
/// accumulator's [`Reduction::BudgetExhausted`] (see [`apply_render_event`]).
fn apply_agent_event(app: &mut App, params: &Value) {
    use burin_tui_protocol::{decode_agent_event, AgentEventInfo};
    use burin_tui_util::skill_state::snapshots_from_skill_state_checkpoint;
    let Some(info) = decode_agent_event(params) else {
        return;
    };
    match info {
        AgentEventInfo::IterationEnd { .. } => {
            events_usage::apply_iteration_usage(app, params);
        }
        AgentEventInfo::PurposeLabel { label, source } => {
            // The flag is read here rather than at render time so a session
            // that never opted in also never accumulates headings it will not
            // draw. Harn owns the words; this only decides whether to show any.
            if app.purpose_labels_enabled {
                app.timeline.push_purpose_label(label, source == "inferred");
            }
        }
        AgentEventInfo::ToolFormatOverride { model, steered } => {
            // THE NOTICE LINE, NOT THE COMPOSER. Harn also writes its own
            // composed warning to stderr for a command-line reader. That line
            // names wire concerns the person is not being asked to decide
            // anything about, so the surface says the consequence instead and
            // leaves the wire words to the diagnostics (bc#8980).
            let subject = model.unwrap_or_else(|| "This model".to_string());
            app.set_ui_notice(Some(if steered {
                format!(
                    "{subject} does not support the way your settings ask for tool calls, so Burin is using the way it does."
                )
            } else {
                format!(
                    "{subject} is set to make tool calls a way it is not measured to handle well. Some tool calls may not work."
                )
            }));
        }
        AgentEventInfo::EscalationReceipt { receipt } => {
            app.set_ui_notice(Some(escalation_receipt_notice(&receipt)));
        }
        AgentEventInfo::SkillState { checkpoint } => {
            app.merge_skill_states(snapshots_from_skill_state_checkpoint(&checkpoint));
        }
        AgentEventInfo::SessionGoalObservation { .. } => {
            // The shared reducer retains this value-free checkpoint for
            // control receipts. It has no interactive presentation.
        }
        AgentEventInfo::ContextTokenBreakdown { breakdown } => {
            app.runtime.set_context_token_breakdown(breakdown);
        }
        AgentEventInfo::GuidanceResolution { resolution } => {
            if app.runtime.guidance_resolution().is_none() {
                app.timeline.push_notice(guidance_resolution_notice(
                    resolution.delivered_count(),
                    resolution.omitted_count(),
                ));
                for file in &resolution.guidance_files {
                    if let Some(notice) = guidance_protection_notice(&file.path, &file.skipped) {
                        app.timeline.push_notice(notice);
                    }
                }
            }
            app.runtime.set_guidance_resolution(resolution);
        }
        AgentEventInfo::ReviewChangeset { summary } => {
            app.overlay_data.review.set_changeset(summary);
        }
        AgentEventInfo::McpCatalogChanged { server, reason } => {
            app.queue_mcp_catalog_refresh();
            app.set_ui_notice(Some(match server {
                Some(server) => format!("MCP catalog changed for {server} ({reason})."),
                None => format!("MCP catalog changed ({reason})."),
            }));
        }
        AgentEventInfo::McpAuthRequired {
            server,
            resource,
            scope,
        } => {
            // Harn sometimes reports the 401 without a resource URL (e.g. a
            // server it could not fully resolve). Fall back to the well-known
            // preset's endpoint so we can still fetch an authorization link
            // instead of dead-ending on a bare notice.
            let resource = if resource.is_empty() {
                crate::mcp_presets::resolve(&server)
                    .filter(|preset| !preset.url.is_empty())
                    .map(|preset| preset.url.clone())
                    .unwrap_or_default()
            } else {
                resource
            };
            if resource.is_empty() {
                app.set_app_notice(format!(
                    "{server} needs to be connected before I can use it. Run `/mcp add {server}` \
                     (or `/mcp presets` to see options)."
                ));
            } else {
                app.queue_mcp_auth(PendingMcpAuth {
                    server,
                    resource,
                    scope,
                });
            }
        }
        AgentEventInfo::FeedbackInjected {
            kind,
            stop_reason: _,
            content,
            delivered,
        } => {
            if kind.as_deref() == Some("parse_guidance") && delivered != Some(false) {
                if let Some(body) = content.filter(|body| !body.trim().is_empty()) {
                    // The remaining paragraphs teach retry syntax to the model.
                    let body = body
                        .trim()
                        .split("\n\n")
                        .next()
                        .unwrap_or_default()
                        .to_string();
                    app.timeline
                        .push_advisory(burin_tui_state::RuntimeAdvisory {
                            kind: "parse_guidance".to_string(),
                            body,
                        });
                }
            }
        }
        AgentEventInfo::LoopStuck {
            message,
            pattern,
            action,
            terminal,
        } => {
            // Deterministic loop/thrash detection flagged a non-progressing
            // pattern. Harn owns the action; the TUI only mirrors the handoff or
            // escalation state so the user sees whether the run continued.
            app.set_ui_notice(Some(loop_stuck_notice(
                message.as_deref(),
                pattern.as_deref(),
                action.as_deref(),
                terminal,
            )));
        }
        AgentEventInfo::AgentTerminal { terminal, .. } => present_terminal_stop(app, &terminal),
        AgentEventInfo::ToolPermissionActivity { .. } => {
            // The shared reducer persisted this typed decision before the
            // presenter ran. No second view-specific policy path is needed.
        }
        AgentEventInfo::IterationStart { .. } => {
            // The loop has opened an iteration; the request may still be in
            // local preparation, queued, or in flight. A text chunk or tool
            // call replaces this phase with the observable activity.
            app.runtime.set_running_phase(Some("preparing response"));
            // A new call writes a new segment: close the one the last call
            // wrote so the two never run together.
            app.timeline.close_streaming_segment();
        }
        AgentEventInfo::HostCheckProgress { progress } => {
            // Burin's own project check holds the turn with no tool row or
            // streamed text; the status line is where a person sees it working.
            let running = matches!(progress.phase.as_str(), "started" | "running");
            app.runtime
                .set_running_phase(running.then_some("checking the project"));
        }
        AgentEventInfo::ProviderAttempts { .. } | AgentEventInfo::LlmCallLog { .. } => {
            // The shared accumulator has already folded both Harn records.
            // Adopt observed provider attempts immediately, including a call
            // that failed before `iteration_end` emitted token usage.
            let attempts = app.turn_acc.usage_llm_call_attempts();
            app.runtime
                .sync_llm_counts_from_turn(app.turn_acc.llm_call_count, attempts);
        }
        AgentEventInfo::ReviewActivity {
            stage,
            phase,
            detail,
        } => {
            // Harn's end-of-turn review holds the turn open without a tool row
            // or streamed text, so the status line is the only place a user can
            // learn why nothing is moving (bc#6934). Label the phase for the
            // duration, then leave a scrollback row for the outcome.
            app.timeline
                .set_last_assistant_draft_state(DraftState::after_review(phase));
            match phase {
                ReviewPhase::Started => {
                    // Held, not merely set: the review makes its own provider
                    // call, which arrives as an ordinary iteration moments
                    // later and would otherwise relabel the line `waiting for
                    // model` on top of this (bc#8747).
                    app.runtime.hold_review(match stage {
                        ReviewStage::Verifier => "running your tests",
                        ReviewStage::Judge => "checking the work",
                    });
                }
                ReviewPhase::Passed
                | ReviewPhase::Failed
                | ReviewPhase::Retrying
                | ReviewPhase::NotRun => {
                    // The review is done holding the turn. Clearing the label
                    // matters even when the turn ends here: a stale "running
                    // your tests" outliving the verifier is the same false
                    // progress claim in the other direction.
                    app.runtime.release_review();
                    // Routine judge success is not a verification claim. A
                    // veto is different: it explains why work continues.
                    if stage != ReviewStage::Judge || phase == ReviewPhase::Retrying {
                        app.timeline.push_notice(review_notice(stage, phase));
                    }
                    // The reviewer's own words are evidence, not an instruction
                    // to the reader. They keep a row of their own, classified
                    // as diagnostic, so the primary transcript carries the
                    // product verdict and the audit view carries both.
                    if let Some(note) = detail
                        .as_deref()
                        .and_then(crate::core::turn_notices::review_detail_notice)
                    {
                        app.timeline
                            .push_coded_notice(note, burin_tui_state::BURIN_REVIEW_DETAIL_CODE);
                    }
                }
            }
        }
        // `budget_exhausted` is handled up front off the accumulator's
        // `Reduction::BudgetExhausted` signal (see `apply_render_event`), so the
        // presenter path is a no-op for it.
        AgentEventInfo::ProviderUsage { .. }
        | AgentEventInfo::BudgetExhausted(_)
        | AgentEventInfo::Other { .. } => {}
    }
    events_usage::apply_live_spend(app);
}

/// Park the blocking spend-limit stop card (burin#1480). Fired when the shared
/// accumulator surfaces a top-level `budget_exhausted` as
/// [`Reduction::BudgetExhausted`]. Renders through the existing approval-modal
/// surface, preferring harn's reported final spend and falling back to the
/// client's mirrored session total.
fn apply_budget_stop(app: &mut App, mut facts: BudgetCeilingFacts) {
    facts.spent_usd = facts
        .spent_usd
        .or_else(|| Some(app.runtime.total_cost_usd()));
    let card = stop_card_request(facts, app.runtime.spend_limits());
    app.show_or_queue_approval(PendingApproval {
        request: card,
        state: ApprovalState::new(),
        // Client-originated card: no harn waitpoint to reply to. The sentinel
        // `request_id` routes the user's choice locally.
        wire_id: Value::Null,
        reply_kind: ApprovalReplyKind::AcpPermission,
        program_reply: None,
        grants_workspace_trust: false,
        session_command: None,
        tool_call_id: None,
    });
}

/// Finalize the active turn: flip the streaming bubble to done and return to
/// idle, clearing the outstanding prompt id. When the turn applied file edits,
/// offer the review pane (#2218) — the staged set survives until the next
/// prompt, so `/review` stays meaningful while the user reads the result.
/// How a turn ended, so the turn-end notification can distinguish a clean
/// completion from an error and stay silent on a user-initiated cancel (Esc
/// means the user is present at the keyboard). A `Failed` turn carries Harn's
/// typed class for product presentation; Harn's canonical store already owns
/// the terminal event and raw diagnostic before this frame reaches Burin.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum TurnOutcome {
    Completed,
    Stopped,
    Failed {
        error: String,
        terminal_class: TurnStopClass,
    },
    Cancelled,
}

#[path = "events_terminal_stop.rs"]
mod events_terminal_stop;
use events_terminal_stop::present_terminal_stop;

#[path = "events_usage.rs"]
mod events_usage;

#[path = "events_compaction.rs"]
mod events_compaction;
use events_compaction::apply_transcript_compacted_notice;

#[path = "events_stream.rs"]
mod events_stream;
use events_stream::{apply_call_progress, apply_cumulative_visible_text};

#[path = "events_prompt_settle.rs"]
mod events_prompt_settle;
use events_prompt_settle::{settle_prompt_error, settle_prompt_result};

pub(super) fn finish_turn(app: &mut App, outcome: TurnOutcome) {
    finish_turn_inner(app, true, outcome);
    // The viewport follows terminal output while its tail-follow sentinel is
    // active. A person who paged upward during the turn keeps that reading
    // position even when the turn settles.
}

fn finish_turn_inner(app: &mut App, record_follow_up_metrics: bool, outcome: TurnOutcome) {
    super::monitor::turn_settled(app, outcome == TurnOutcome::Completed);
    // Capture the turn's elapsed BEFORE we flip the runtime to idle:
    // `running_header` only reports while the status is still `Running`. Used to
    // honor the notification `minTurnSeconds` floor and to accumulate session
    // wall clock into the persisted usage rollup (burin#5343).
    let turn_elapsed = app
        .runtime
        .running_header(std::time::Instant::now())
        .map(|header| header.elapsed);
    let elapsed_secs = turn_elapsed.map(|d| d.as_secs()).unwrap_or(0);
    let turn_wall_ms = turn_elapsed.map(|d| d.as_millis() as u64).unwrap_or(0);
    if matches!(outcome, TurnOutcome::Cancelled) {
        mark_in_flight_tool_calls_cancelled(app);
    } else {
        mark_in_flight_tool_calls_finished(app, "ended without terminal update");
    }
    let is_completed = matches!(outcome, TurnOutcome::Completed);
    let is_failed = matches!(outcome, TurnOutcome::Failed { .. });
    let last_assistant_id = app.timeline.finish_streaming();
    app.runtime.set_status(AgentStatus::Idle);
    let had_active_prompt = app.take_turn_identity();
    if had_active_prompt {
        app.runtime.record_turn_wall_clock_ms(turn_wall_ms);
    }
    if had_active_prompt {
        // A real turn settled: fold-in of the full text + adopted totals is done
        // synchronously above, so owe the render loop one unconditional terminal
        // repaint of the settled state. This guarantees the screen matches state
        // even when the turn ends on an arm that would otherwise only repaint a
        // still-pending coalesced streaming frame (missed-final-repaint defect).
        app.arm_settle_repaint();
        app.lane.note_turn_boundary();
    }
    // Record the completed turn's wall-clock on its final assistant segment so
    // the transcript renders the `Burin · worked for 36s` header suffix. Only a
    // real completed turn earns a duration badge — cancels and failures don't.
    if had_active_prompt && is_completed {
        if let (Some(id), Some(elapsed)) = (last_assistant_id.as_ref(), turn_elapsed) {
            app.timeline
                .set_message_turn_duration(id, elapsed.as_millis() as u64);
        }
    }
    // Opt-in turn-end notification. Only fire when a real prompt was in flight,
    // and never on a user cancel (the user is already present). The config +
    // notifier own the enabled/focus/min-turn gating.
    if had_active_prompt {
        app.clear_turn_steering();
        match &outcome {
            TurnOutcome::Completed => app.fire_notification(
                burin_tui_util::notification_config::NotificationEvent::TurnComplete,
                elapsed_secs,
            ),
            TurnOutcome::Failed { .. } | TurnOutcome::Stopped => app.fire_notification(
                burin_tui_util::notification_config::NotificationEvent::Failed,
                elapsed_secs,
            ),
            TurnOutcome::Cancelled => {}
        }
    }
    if had_active_prompt {
        app.set_follow_up_suggestions(generate_follow_up_suggestions(&app.timeline));
        if record_follow_up_metrics {
            app.record_follow_up_suggestions_shown();
        }
    }
    // Deterministic turn-end convergence verdict (no LLM): surfaces whether the
    // turn's last verification passed, failed, or never ran after edits — the
    // honest signal that the agent isn't silently leaving red/unverified work,
    // and the anti-"false done" counterpart to model prose. Subsumes the old
    // bare "Agent edited N files" notice. Ordinary convergence copy is skipped
    // while Review is open (the diff itself is the surface there); failed-turn
    // recovery is always persisted because it explains whether edits remain and
    // names the run-level checkpoint command.
    let edited_paths = app.overlay_data.review.turn_changed_paths();
    let unlisted_changes = app.overlay_data.review.has_unlisted_command_changes();
    let checkpoint_id = app
        .overlay_data
        .review
        .run_checkpoint_id()
        .map(ToString::to_string);
    if had_active_prompt && is_failed && !edited_paths.is_empty() {
        let (transcript, status) =
            failed_turn_edit_recovery_notice(&edited_paths, checkpoint_id.as_deref());
        app.set_notice_with_status(transcript, status);
    } else if had_active_prompt && app.ui.overlay() != burin_tui_state::Overlay::Review {
        let completion_receipt = app.host_session_controls.completion_receipt();
        if let Some(notice) = turn_convergence_notice(
            &app.timeline,
            &edited_paths,
            unlisted_changes,
            completion_receipt.as_ref(),
        ) {
            if app.turn_ended_on_terminal_stop {
                // A terminal checkpoint already said why the turn stopped, and
                // that sticky line outranks the verdict: a user who reads only
                // the status bar must not be told the turn merely left work
                // unverified when it was actually halted. Keep both facts by
                // writing the verdict to the transcript alone.
                app.timeline.push_notice(notice);
            } else {
                app.set_ui_notice(Some(notice));
            }
        }
    }
    if had_active_prompt {
        app.turn_ended_on_terminal_stop = false;
    }

    // Persist the interactive conversation now the turn is fully settled, so the
    // portal, feedback anchoring, and replay can see this session at all. Silent
    // persistence loss is the bug (#4480); a write failure is surfaced LOUDLY.
    if had_active_prompt {
        // This write makes a new record where the chat's own was deleted.
        app.warn_if_shown_chat_was_deleted();
        persist_interactive_conversation_turn(app);
        app.note_shown_chat_is_saved();
        super::session_naming::name_session_once(app);
    }
}

/// Project settled interactive metadata into Harn's canonical session row.
/// Harn already owns the ordered message/tool/terminal event chronology; this
/// path only supplies product metadata and cumulative usage.
fn persist_interactive_conversation_turn(app: &mut App) {
    let Some(session_id) = app.session_id.clone() else {
        return;
    };

    let task = app
        .timeline
        .messages()
        .find(|message| message.role == MessageRole::User)
        .map(|message| message.text.clone())
        .unwrap_or_default();

    // Session-cumulative usage (monotonic; never regresses across turns) so each
    // patch carries a growing rollup the portal can diff into a span tree.
    let usage = app.runtime.usage();
    let (input_tokens, output_tokens) = (usage.input_tokens, usage.output_tokens);
    let selected = app.host_session_controls.selected_model();
    let provider = selected.provider.clone();
    let model = selected.model.clone();
    let pipeline_logs = app
        .turn_acc
        .pipeline_logs
        .iter()
        .map(|event| ConversationPipelineLog {
            level: &event.level,
            message: &event.message,
            fields: event.fields.as_ref(),
        })
        .collect::<Vec<_>>();

    let record = ConversationMetadata {
        session_id: &session_id,
        parent_session_id: app.parent_session_id.as_deref(),
        task: &task,
        provider: &provider,
        model: &model,
        input_tokens,
        output_tokens,
        pipeline_logs: &pipeline_logs,
        pipeline_logs_dropped: app.turn_acc.pipeline_logs_dropped,
    };

    let had_saved_copy = matches!(app.persistence_state, ConversationPersistenceState::Healthy);
    let result = persist_interactive_turn(&app.project_root, &record, "tui");
    match result {
        Ok(_) => app
            .persistence_state
            .record_success(ConversationPersistenceFailureStage::TurnWrite),
        Err(error) => {
            let already_failed = app
                .persistence_state
                .is_failed_at(ConversationPersistenceFailureStage::TurnWrite);
            app.persistence_state = ConversationPersistenceState::Failed {
                stage: ConversationPersistenceFailureStage::TurnWrite,
                reason: error.to_string(),
            };
            if !already_failed {
                app.set_app_notice(conversation_persistence_failure_notice(
                    &app.project_root,
                    &session_id,
                    &error.to_string(),
                    had_saved_copy,
                ));
            }
        }
    }
}

pub(super) fn conversation_persistence_failure_notice(
    project_root: &str,
    session_id: &str,
    error: &str,
    had_saved_copy: bool,
) -> String {
    let store_path = burin_tui_util::session_catalog::canonical_session_store_path(project_root);
    if had_saved_copy {
        burin_tui_util::localized_format!(
            "This turn could not update the saved conversation. Your last saved copy is session {session_id} at {}.",
            store_path.display(),
            session_id = session_id
        )
    } else {
        burin_tui_util::localized_format!(
            "This conversation could not be saved: {error}. Save location: {} (session {session_id}).",
            store_path.display(),
            error = error,
            session_id = session_id
        )
    }
}

/// Interrupt the in-flight turn (Esc while a turn is active). Sends ACP
/// `session/cancel` as a notification so harn aborts the running pipeline and
/// replies to the original `session/prompt` with `stopReason: "cancelled"`,
/// then finalizes the turn *locally* so the UI returns to idle immediately
/// (without waiting on the wire round-trip) and never leaves a half-rendered
/// tool call: any still-running tool call is marked terminal. The late
/// `Response`/`Error` frame for the cancelled prompt then no longer matches
/// (`active_prompt_id` is cleared). Its typed terminal is adopted into the
/// stopped prompt's receipt without resuming or completing a newer turn.
///
/// When idle, only withdraw queued work. With an active prompt but no session
/// id, finalize locally; there is no remote session to notify.
pub(super) fn cancel_turn(app: &mut App, transport: &dyn AcpClientTransport) -> Result<()> {
    super::monitor::pause(app);
    // Withdraw future work even when there is no active turn left to cancel.
    // Harn's pending messages go first: one still pending when the cancel
    // lands would survive it and open the next turn.
    let dropped_prompts = app.discard_queued_prompts() + app.withdraw_pending_deliveries(transport);
    // A prompt still waiting on its pre-turn checkpoint has not reached the
    // engine, so there is nothing to cancel on the wire — put the text back in
    // the composer and say so. The checkpoint worker finishes on its own; its
    // callback carries a ticket no parked prompt holds, so it releases nothing,
    // not even a prompt the user submitted after this Esc.
    if let Some(cancelled) = super::actions::cancel_pending_checkpoint_submission(app) {
        let mut notice = match cancelled.deferred_command {
            Some(command) => {
                burin_tui_util::localized_format!(
                    "Message cancelled before it was sent. Discarded queued {command}.",
                    command = command
                )
            }
            None => {
                burin_tui_util::localization::translate("Message cancelled before it was sent.")
                    .to_string()
            }
        };
        if let Some(suffix) = App::discarded_queued_prompts_notice(dropped_prompts) {
            notice.push_str(&suffix);
        }
        app.set_notice(notice);
        return Ok(());
    }
    if !app.is_turn_active() {
        if let Some(notice) = App::discarded_queued_prompts_notice(dropped_prompts) {
            app.set_ui_notice_coded(notice.trim(), burin_tui_state::BURIN_TURN_CANCELLED_CODE);
        }
        return Ok(());
    }
    // Capture evidence before answering approval closes its wait marker and
    // cancellation turns every in-flight row into an undifferentiated error.
    let edits = app
        .overlay_data
        .review
        .cancellation_disclosure(&app.timeline);
    // If a tool was waiting on the user's approval when the turn was cancelled,
    // answer it as cancelled first so the engine's blocked permission waiter
    // unblocks instead of being silently dropped (see
    // `App::answer_pending_approval_cancelled`).
    app.answer_pending_approval_cancelled(transport)?;
    app.refuse_waiting_approvals(transport)?;
    if let Some(session_id) = app.session_id.clone() {
        transport.notify(
            burin_tui_protocol::method::SESSION_CANCEL,
            burin_tui_protocol::session_cancel_params(&session_id),
        )?;
    }
    app.remember_active_stop_receipt();
    // The cancel stops the session's background commands too, and their rows
    // were just marked cancelled with the rest; stop feeding them output.
    app.background_commands.clear();
    finish_turn_inner(app, false, TurnOutcome::Cancelled);
    app.ignore_late_turn_frames = true;
    app.clear_follow_up_suggestions();
    let mut notice = match app.discard_deferred_conversation_command() {
        Some(command) => burin_tui_util::localized_format!(
            "Turn cancelled. Discarded queued {command}.",
            command = command
        ),
        None => burin_tui_util::localization::translate("Turn cancelled.").to_string(),
    };
    if let Some(suffix) = App::discarded_queued_prompts_notice(dropped_prompts) {
        notice.push_str(&suffix);
    }
    // Coded, because a stop the reader asked for is a decision and not a
    // remark. An uncoded row is `Informational` and disappears at `minimal`
    // density, which is how a stopped turn came to be indistinguishable from a
    // finished one: the acknowledgement was written and then filtered out, and
    // the work that would have followed is absent either way (bc#6514).
    if let Some((details, status)) = cancelled_turn_edit_recovery_notice(&edits) {
        app.set_notice_with_status_coded(
            format!("{notice}\n{details}"),
            format!("{notice} {status}"),
            burin_tui_state::BURIN_TURN_CANCELLED_CODE,
        );
    } else {
        app.set_ui_notice_coded(&notice, burin_tui_state::BURIN_TURN_CANCELLED_CODE);
    }
    Ok(())
}

/// Close any non-terminal (Pending/Running) tool call as stopped, so a
/// cancelled turn leaves no spinner or half-rendered tool call in the
/// transcript and no call reads as failed before Harn says what it did.
fn mark_in_flight_tool_calls_cancelled(app: &mut App) {
    app.finish_in_flight_tool_calls_cancelled();
}

fn mark_in_flight_tool_calls_finished(app: &mut App, preview: &str) {
    let in_flight: Vec<u64> = app
        .timeline
        .tool_calls()
        .filter(|entry| {
            !entry.status.is_terminal() && !app.background_commands.tracks_row(entry.row_key)
        })
        .map(|entry| entry.row_key)
        .collect();
    for row_key in in_flight {
        app.timeline
            .set_tool_row_state(row_key, ToolStatus::Error, Some(preview.to_string()));
    }
}
