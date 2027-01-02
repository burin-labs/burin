//! The words a headless operator reads when a turn did not finish.
//!
//! Split out of `outcome.rs` so the composer, its evidence, and the shared
//! host-request pointer sit together: they are one job, and the outcome module
//! around them is about classification rather than prose.

use super::AgentTurnOutcomeRequirements;
use crate::engine_driver::AgentTurn;
use burin_tui_session_core::{
    incomplete_reason_summary, inference_refusal_summary, policy_stop_remedy,
    reason_names_policy_stop, AbandonmentEvidence, KeyRejectionProvider, ModelReach,
    PolicyStopSurface, StopEvidence, TerminalStop, TurnAnswerState, WorkDone,
};
use burin_tui_util::localization::translate;

pub(in crate::subcommands::engine) fn incomplete_message(
    turn: &AgentTurn,
    requirements: AgentTurnOutcomeRequirements,
) -> String {
    // Human explanation FIRST (F3): a non-completed turn's user-facing `error`
    // must read as plain words, not a raw ~170-entry host-request trace. The
    // machine `reason` stays visible in prose and, authoritatively, in the
    // `incomplete_reason` field; the full trace is preserved in the structured
    // `host_requests` array, so `error` only carries a compact forensic pointer
    // to it rather than inlining the dump. See the live-bytes doctrine (L3/L4).
    let reason = turn
        .incomplete_reason
        .as_deref()
        .unwrap_or("unknown_incomplete");
    // The remedy clause is the surface's to add: the shared humanizer knows the
    // stop, this caller knows whether the workspace is data-only, untrusted, or
    // governed by the permission policy. Key it on denial evidence as well as
    // the terminal class: the trust gate refused every edit in the issue's run,
    // but the loop ended on `completion_unverified` rather than a policy stop,
    // and an error that never named trust was the whole complaint (#7868).
    let evidence = stop_evidence(turn);
    // A stopped turn has no final answer, so its landed work is the only
    // account an operator gets of what to keep or review.
    let work = WorkDone::from_tool_call_events(&turn.tool_call_events)
        .sentence()
        .map(|sentence| format!(" {sentence}"))
        .unwrap_or_default();
    // Harn reports a privacy-boundary refusal under the policy class. The
    // typed refusal says which it was, and its remedy is not the policy's.
    let refusal = turn
        .inference_refusal
        .as_ref()
        .filter(|_| reason_names_policy_stop(reason));
    let remedy = if refusal.is_some() {
        ""
    } else if requirements.workspace_authority.is_data_only() {
        if evidence.denied > 0 {
            translate(" This workspace was treated as data: reading was allowed, while commands, network, desktop, and workspace edits were deliberately blocked.")
        } else {
            ""
        }
    } else if reason_names_policy_stop(reason) {
        policy_stop_remedy(
            requirements.untrusted_workspace,
            PolicyStopSurface::Headless,
        )
    } else if requirements.untrusted_workspace && evidence.denied > 0 {
        policy_stop_remedy(true, PolicyStopSurface::Headless)
    } else {
        ""
    };
    // Typed facts select localized recovery. The raw reason below preserves
    // provider diagnostics and searchable tokens without translating them.
    let human = match refusal {
        Some(refusal) => inference_refusal_summary(refusal, PolicyStopSurface::Headless),
        None => match turn
            .terminal_outcome
            .as_ref()
            .and_then(TerminalStop::from_checkpoint)
            .map(|stop| match turn.key_rejection.as_ref() {
                Some(rejection) => stop.with_key_rejection(rejection.provider.as_ref().map(|id| {
                    KeyRejectionProvider {
                        id: id.clone(),
                        display_name: id.clone(),
                    }
                })),
                None => stop,
            }) {
            Some(stop) => stop.summary(&evidence),
            None => incomplete_reason_summary(reason, &evidence),
        },
    };
    burin_tui_util::localized_format!(
        "{message} (machine reason: {reason}; {host_requests})",
        message = format!("{human}{remedy}{work}{}", failed_check_sentence(turn)),
        reason = reason,
        host_requests = host_request_summary(&turn.host_requests),
    )
}

/// The check that was still red when the run ended, as a sentence to append. Empty when none was.
pub(super) fn failed_check_sentence(turn: &AgentTurn) -> String {
    turn.completion_receipt
        .as_ref()
        .and_then(|receipt| receipt.get("failed_check"))
        .and_then(serde_json::Value::as_str)
        .filter(|command| !command.is_empty())
        .map(|command| {
            burin_tui_util::localized_format!(" `{command}` still fails.", command = command)
        })
        .unwrap_or_default()
}

/// The tool-call tally plus whether the turn ever reached a model, which is the
/// fact that separates "the model went quiet" from "the model was never asked".
fn stop_evidence(turn: &AgentTurn) -> StopEvidence {
    StopEvidence {
        answer_state: TurnAnswerState::from_text(&turn.assistant_text),
        // Harn's verdict, when it convicted this run. Without it the summary can
        // only report the terminal kind, which names no cause.
        abandonment: AbandonmentEvidence::from_wire(turn.abandonment.as_ref()),
        model_reach: ModelReach::from_provider_requests(turn.observed_provider_requests()),
        ..StopEvidence::from_tool_call_events(&turn.tool_call_events)
    }
}

/// A compact forensic pointer to the host-request trace for a user-facing error
/// string: the count plus where the full trace lives, NOT the full join. The
/// complete ordered trace stays in the envelope's structured `host_requests`
/// array, which is the authority for forensics.
///
/// This is the ONE owner of that pointer, shared by every failure-message
/// builder (`incomplete_message`, `tool_path_not_exercised_message`,
/// `no_response_message`, `budget_exhausted_message`) so the raw-trace-in-error
/// class is killed everywhere, not re-formatted per site (bc#5230).
pub(super) fn host_request_summary(
    host_requests: &[crate::engine_driver::HostRequestRecord],
) -> String {
    match host_requests.len() {
        0 => translate("no host requests recorded").to_string(),
        1 => translate("1 host request recorded — see `host_requests` for the full trace")
            .to_string(),
        count => burin_tui_util::localized_format!(
            "{count} host requests recorded — see `host_requests` for the full trace",
            count = count,
        ),
    }
}

pub(super) fn no_response_message(
    host_requests: &[crate::engine_driver::HostRequestRecord],
) -> String {
    // The `[no-response]` sentinel prefix is load-bearing (the runner routes on
    // it); the raw trace is demoted to the compact shared pointer (bc#5230).
    format!(
        "[no-response] {}",
        burin_tui_util::localized_format!(
            "agent completed without a final assistant response. {host_requests}. Rerun with HARN_LLM_TRANSCRIPT_DIR=<dir> to inspect provider calls.",
            host_requests = host_request_summary(host_requests),
        ),
    )
}
