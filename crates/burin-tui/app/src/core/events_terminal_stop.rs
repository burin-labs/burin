//! The words a turn's typed terminal stop puts on the status line.
//!
//! Split out of `events.rs`, which sits at the file-length cap. One job: pick
//! the policy, privacy-refusal, or stop-class explanation for a terminal and
//! show it once.

use super::*;
use burin_tui_session_core::{KeyRejectionProvider, ModelReach};

/// Both terminal checkpoints and owned prompt responses use this presentation.
pub(super) fn present_terminal_stop(app: &mut App, terminal: &Value) {
    if !app.turn_acc.prompt_terminal_receipt().decides_turn() {
        return;
    }
    let Some(kind) = terminal
        .get("kind")
        .and_then(Value::as_str)
        .map(HarnAgentTerminalKind::from_wire)
        .filter(|kind| *kind != HarnAgentTerminalKind::Natural)
    else {
        return;
    };
    app.turn_ended_on_terminal_stop = true;
    if kind == HarnAgentTerminalKind::UserCancelled {
        // Local cancellation already disclosed any edits that need recovery.
        if !app.ignore_late_turn_frames {
            app.set_ui_notice_coded(
                burin_tui_util::localization::translate("Turn cancelled."),
                burin_tui_state::BURIN_TURN_CANCELLED_CODE,
            );
        }
        return;
    }
    if let Some(policy_stop) = policy_stop_summary(
        terminal,
        burin_tui_permissions::workspace_is_untrusted_read_only(&app.project_root),
        PolicyStopSurface::Interactive,
    ) {
        let notice = match app.turn_acc.inference_refusal.as_ref() {
            Some(refusal) => inference_refusal_summary(refusal, PolicyStopSurface::Interactive),
            None => policy_stop,
        };
        app.set_ui_notice_sticky(Some(notice));
        return;
    }
    let answer_text =
        assistant_text_for_turn(&app.turn_acc.assistant_text, app.turn_final_reply.as_ref());
    let rejecting_provider = app.turn_acc.key_rejection.as_ref().map(|rejection| {
        rejection
            .provider
            .as_deref()
            .map(|provider| KeyRejectionProvider {
                id: provider.to_string(),
                display_name: app.provider_display_name(provider),
            })
    });
    let stop = TerminalStop::from_checkpoint(terminal).map(|stop| match rejecting_provider {
        Some(provider) => stop.with_key_rejection(provider),
        None => stop,
    });
    let evidence = StopEvidence {
        answer_state: TurnAnswerState::from_text(&answer_text),
        abandonment: AbandonmentEvidence::from_wire(
            app.host_session_controls.abandonment().as_ref(),
        ),
        model_reach: ModelReach::from_provider_requests(app.turn_acc.observed_provider_requests()),
        ..StopEvidence::from_tool_call_events(&app.turn_acc.tool_call_events)
    };
    app.set_ui_notice_sticky(Some(match &stop {
        Some(stop) => stop.summary_with_model_selector(&evidence, Some("`/model`")),
        None => incomplete_reason_summary(&format!("agent_terminal_{}", kind.as_str()), &evidence),
    }));
}
