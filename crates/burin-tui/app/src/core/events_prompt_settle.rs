//! Settling the running turn from its terminal frame. Our own prompt's
//! response and the idle `state_update` of a turn Harn opened for a delivery
//! carry the same shapes, so both kinds of turn end here.

use super::*;
use burin_tui_host::SelectedModel;

fn failure_model_label(app: &App, selection: &SelectedModel) -> Option<String> {
    if selection.provider.trim().is_empty() && selection.model.trim().is_empty() {
        return None;
    }
    Some(crate::view::selected_model_label(&app.project_root, selection).name)
}

/// Settle the running turn from its result: our prompt's response, or the
/// idle `state_update` of a turn Harn opened, which carries the same shape.
pub(super) fn settle_prompt_result(app: &mut App, result: &Value) {
    let kind = app.turn_acc.adopt_prompt_result(result);
    let outcome = match kind {
        Some(kind)
            if kind != HarnAgentTerminalKind::Natural
                && app.turn_acc.prompt_terminal_receipt().decides_turn() =>
        {
            if !app.turn_ended_on_terminal_stop {
                if let Some(terminal) = app.turn_acc.terminal_outcome.clone() {
                    present_terminal_stop(app, &terminal);
                }
            }
            if kind == HarnAgentTerminalKind::UserCancelled {
                TurnOutcome::Cancelled
            } else {
                TurnOutcome::Stopped
            }
        }
        _ => {
            render_final_reply_fallback_if_empty(app);
            TurnOutcome::Completed
        }
    };
    let goal = app.turn_acc.goal_outcome.clone();
    let cancelled = outcome == TurnOutcome::Cancelled;
    let completed = outcome == TurnOutcome::Completed;
    finish_turn(app, outcome);
    if let Some(goal) = goal.filter(|_| !cancelled) {
        // A stop already holds the status line with its reason.
        crate::core::goal_outcome::present(app, &goal, completed);
    }
}

/// Settle the running turn from its failure, for either kind of turn.
pub(super) fn settle_prompt_error(app: &mut App, message: &str, data: Option<&Value>) {
    let prompt_failure = data.and_then(HarnPromptErrorData::decode);
    let selected_label = || failure_model_label(app, &app.host_session_controls.selected_model());
    let model_tag = match prompt_failure.as_ref() {
        Some(failure) if failure.route_unknown => None,
        Some(failure) => failure_model_label(
            app,
            &SelectedModel {
                provider: failure.provider.clone().unwrap_or_default(),
                model: failure.model.clone().unwrap_or_default(),
                ..Default::default()
            },
        )
        .or_else(selected_label),
        None => selected_label(),
    };
    let terminal_class = classify_prompt_error(message, data);
    let completed_commands = completed_run_command_count(app);
    let provider_name = prompt_failure
        .as_ref()
        .filter(|failure| !failure.route_unknown)
        .and_then(|failure| failure.provider.as_deref())
        .map(|provider| app.provider_display_name(provider));
    let notice = turn_error_notice_for_prompt_failure_with_completed_commands(
        terminal_class,
        message,
        model_tag.as_deref(),
        prompt_failure.as_ref(),
        (completed_commands > 0).then_some(completed_commands),
        provider_name.as_deref(),
    );
    set_error_with_status(app, notice.transcript, notice.status);
    finish_turn(
        app,
        TurnOutcome::Failed {
            error: message.to_string(),
            terminal_class,
        },
    );
}
