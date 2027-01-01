//! The user-facing sentence for a turn event.
//!
//! Every function here answers the same question — what does a person read when
//! this happened — and none of them touch application state. Keeping them in
//! one place holds the product vocabulary together: a user is told the checks
//! passed or the run was stopped, never `reserved_terminal_verify` or
//! `pace_cutoff`. The raw kinds stay in the event stream for diagnostics.
//!
//! The wire lookups below sit here because the notices are their main consumer;
//! `events.rs` imports them back for the parts of the event mapper that read
//! the same shapes.

use burin_tui_protocol::{ReviewPhase, ReviewStage};
use serde_json::Value;

use super::overlay_data::CancelledEditDisclosure;

pub(super) fn cancelled_turn_edit_recovery_notice(
    edits: &CancelledEditDisclosure,
) -> Option<(String, String)> {
    let mut details = Vec::new();
    let mut status = Vec::new();
    if !edits.completed_paths.is_empty() {
        details.push(format!(
            "Completed edit operations are available in /review:\n{}",
            edits
                .completed_paths
                .iter()
                .map(|path| format!("- {path}"))
                .collect::<Vec<_>>()
                .join("\n"),
        ));
        status.push(format!(
            "completed edits: {} (/review)",
            edits.completed_paths.len()
        ));
    }
    if !edits.interrupted_paths.is_empty() {
        details.push(format!(
            "Interrupted edit attempts may have left incomplete changes:\n{}\nInspect these files before continuing.",
            edits.interrupted_paths.iter().map(|path| format!("- {path}")).collect::<Vec<_>>().join("\n"),
        ));
        status.push(format!(
            "interrupted edits: {} (inspect files)",
            edits.interrupted_paths.len()
        ));
    }
    (!details.is_empty()).then(|| (details.join("\n"), format!("{}.", status.join("; "))))
}

pub(super) fn string_path<'a>(value: &'a Value, path: &[&str]) -> Option<&'a str> {
    let mut cursor = value;
    for key in path {
        cursor = cursor.get(*key)?;
    }
    cursor.as_str().filter(|text| !text.is_empty())
}

pub(super) fn f64_path(value: &Value, path: &[&str]) -> Option<f64> {
    let mut cursor = value;
    for key in path {
        cursor = cursor.get(*key)?;
    }
    cursor.as_f64().filter(|number| number.is_finite())
}

pub(super) fn u64_path(value: &Value, path: &[&str]) -> Option<u64> {
    let mut cursor = value;
    for key in path {
        cursor = cursor.get(*key)?;
    }
    cursor.as_u64()
}

pub(super) fn escalation_receipt_notice(receipt: &Value) -> String {
    let provider = string_path(receipt, &["to_model", "provider"]);
    let model = string_path(receipt, &["to_model", "model"]);
    let target = match (provider, model) {
        (Some(provider), Some(model)) => format!("{provider}/{model}"),
        (Some(provider), None) => provider.to_string(),
        (None, Some(model)) => model.to_string(),
        (None, None) => "the configured smart model".to_string(),
    };
    let failures = u64_path(receipt, &["verify_failures_before"])
        .or_else(|| u64_path(receipt, &["consecutive_failed_verifications"]))
        .unwrap_or(0);
    let plural = if failures == 1 { "" } else { "s" };
    let mut message = format!(
        "Escalated verification repair to {target} after {failures} failed verify run{plural}."
    );
    if let Some(turns) = u64_path(receipt, &["turns_before_escalation"]) {
        if turns > 0 {
            let turn_plural = if turns == 1 { "" } else { "s" };
            message.push_str(&format!(" Stayed cheap for {turns} turn{turn_plural}."));
        }
    }
    // Positive savings is the moat-proving headline; a present-but-zero/negative
    // figure (or no counterfactual at all) falls back to the actual session cost
    // rather than asserting a non-existent saving.
    let positive_savings =
        f64_path(receipt, &["cost", "dollars_saved_usd"]).filter(|saved| *saved > 0.0);
    if let Some(saved) = positive_savings {
        message.push_str(&format!(" Estimated savings vs all-frontier: ${saved:.4}."));
    } else if let Some(actual) = f64_path(receipt, &["cost", "actual_cost_usd"]) {
        message.push_str(&format!(" Session cost so far: ${actual:.4}."));
    }
    message
}

pub(super) fn stance_transition_notice(
    phase: &str,
    escape_tool: &str,
    allowed_tools: &[String],
    justification: Option<&str>,
    consent: Option<&str>,
    reason: Option<&str>,
) -> String {
    let via = if escape_tool.trim().is_empty() {
        String::new()
    } else {
        format!(" via {escape_tool}")
    };
    let mut message = match phase {
        "armed" => {
            "Read-only stance armed. Mutating tools are hidden until write access is granted."
                .to_string()
        }
        "write_access_granted" => format!("Write access granted{via}."),
        "write_access_denied" => format!("Write access denied{via}."),
        "disarmed" => "Read-only stance disarmed. Mutating tools are available again.".to_string(),
        other if other.trim().is_empty() => "Read-only stance updated.".to_string(),
        other => format!("Read-only stance updated: {other}."),
    };

    if phase == "armed" && !allowed_tools.is_empty() {
        message.push_str(&format!(" Allowed tools: {}.", allowed_tools.join(", ")));
    }
    if let Some(detail) = reason.or(justification).or(consent) {
        message.push_str(&format!(" {detail}"));
    }
    message
}

/// Human-facing notice text for a finished end-of-turn review (bc#6934).
///
/// Plain product vocabulary: a user is told the tests ran or the work was
/// checked, never `reserved_terminal_verify` or `judge_decision`. The raw kinds
/// stay in the event stream for diagnostics.
///
/// The reviewer's own `detail` prose is deliberately NOT appended here. It used
/// to be, which is how a judge's instructions to the agent ("Proceed with the
/// required edit...") ended up addressed to the reader in the primary
/// transcript. It is now its own diagnostic notice; see
/// [`review_detail_notice`].
pub(super) fn review_notice(stage: ReviewStage, phase: ReviewPhase) -> String {
    String::from(match (stage, phase) {
        (ReviewStage::Verifier, ReviewPhase::Passed) => "Checks passed.",
        (ReviewStage::Verifier, ReviewPhase::Failed) => "Checks did not pass.",
        (ReviewStage::Verifier, ReviewPhase::Retrying) => {
            "Checks did not pass — the agent gets another turn to fix it."
        }
        (ReviewStage::Judge, ReviewPhase::Passed) => "Reviewed the work: finished.",
        (ReviewStage::Judge, ReviewPhase::Failed) => "Reviewed the work: not finished.",
        (ReviewStage::Judge, ReviewPhase::Retrying) => {
            "The agent is not finished yet and is continuing."
        }
        (_, ReviewPhase::NotRun) => "The review did not run.",
        // `Started` never reaches here; it labels the running phase instead.
        (_, ReviewPhase::Started) => "Reviewing the work.",
    })
}

/// The reviewer's verbatim prose, as its own row.
///
/// Kept, never discarded: at the full density it is exactly what an auditor
/// wants. It carries a Burin-owned code so the classification is a typed
/// lookup rather than a renderer matching on the wording, which belongs to the
/// reviewer and changes without notice.
pub(super) fn review_detail_notice(detail: &str) -> Option<String> {
    let trimmed = detail.trim();
    (!trimmed.is_empty()).then(|| format!("Reviewer note: {trimmed}"))
}

/// Human-facing notice text for a `loop_stuck` agent event.
pub(super) fn loop_stuck_notice(
    message: Option<&str>,
    pattern: Option<&str>,
    action: Option<&str>,
    terminal: bool,
) -> String {
    let mut notice = match action {
        Some("escalate") | Some("escalated") => String::from("Stuck repair escalated"),
        Some("handoff") => String::from("Stuck repair handoff"),
        _ => String::from("Possible loop detected"),
    };
    if let Some(pattern) = pattern {
        notice.push_str(&format!(" ({pattern})"));
    }
    notice.push('.');
    if let Some(message) = message {
        notice.push(' ');
        notice.push_str(message);
    }
    if terminal || action == Some("handoff") {
        notice.push_str(" The run stopped with an honest handoff.");
    } else if matches!(action, Some("escalate") | Some("escalated")) {
        notice.push_str(" The next repair turn will use the configured stronger model.");
    } else {
        notice.push_str(" The run was not stopped — steer it or stop it yourself.");
    }
    notice
}

pub(super) fn failed_turn_edit_recovery_notice(
    edited_paths: &[String],
    checkpoint_id: Option<&str>,
) -> (String, String) {
    debug_assert!(!edited_paths.is_empty());
    let count = edited_paths.len();
    let noun = if count == 1 { "file" } else { "files" };
    let files = edited_paths
        .iter()
        .map(|path| format!("- {path}"))
        .collect::<Vec<_>>()
        .join("\n");
    let headline = format!("Turn failed after changing {count} {noun}:");

    match checkpoint_id {
        Some(checkpoint_id) => {
            let command = format!("/checkpoint revert {checkpoint_id}");
            (
                burin_tui_util::localized_format!("{headline}\n{files}\nThe changes are still in your working tree. Keep them to continue, inspect or discard individual edits with `/review`, or preview an undoable whole-turn revert with `{command}`.", command = command, files = files, headline = headline),
                burin_tui_util::localized_format!("Turn failed after changing {count} {noun} — keep them, /review, or {command}.", command = command, count = count, noun = noun),
            )
        }
        None => (
            burin_tui_util::localized_format!("{headline}\n{files}\nThe changes are still in your working tree. Keep them to continue, or inspect and discard individual edits with `/review`. No whole-turn checkpoint is available for this workspace.", files = files, headline = headline),
            burin_tui_util::localized_format!("Turn failed after changing {count} {noun} — keep them or use /review; no checkpoint is available.", count = count, noun = noun),
        ),
    }
}

/// The line for an instruction file that a path rule kept out of the prompt.
pub(super) fn guidance_protection_notice(path: &str, skipped: &str) -> Option<String> {
    match skipped {
        "outside_project" => Some(burin_tui_util::localized_format!(
            "{path} leads to a file outside the project and wasn't read.",
            path = path
        )),
        "path_rule" => Some(burin_tui_util::localized_format!(
            "{path} wasn't read, because a path rule protects it or a file it imports.",
            path = path
        )),
        "rules_unchecked" => Some(burin_tui_util::localized_format!(
            "{path} wasn't read, because the path rules couldn't be checked.",
            path = path
        )),
        _ => None,
    }
}

/// The session-open line for the guidance files the prompt assembly resolved.
/// Omissions are named because a file dropped for budget otherwise reads the
/// same as one that was never found.
pub(super) fn guidance_resolution_notice(loaded: usize, omitted: usize) -> String {
    let noun = if loaded == 1 { "file" } else { "files" };
    if omitted == 0 {
        burin_tui_util::localized_format!(
            "Workspace guidance: {loaded} {noun} loaded. Use /context for paths and scopes.",
            loaded = loaded,
            noun = noun
        )
    } else {
        burin_tui_util::localized_format!("Workspace guidance: {loaded} {noun} loaded, {omitted} omitted. Use /context for paths and scopes.", loaded = loaded, noun = noun, omitted = omitted)
    }
}

#[cfg(test)]
mod escalation_notice_tests {
    use super::{escalation_receipt_notice, failed_turn_edit_recovery_notice};
    use serde_json::json;

    #[test]
    fn renders_target_failures_turns_and_savings() {
        let receipt = json!({
            "schema": "burin.escalation_receipt.v1",
            "to_model": { "provider": "anthropic", "model": "claude-opus-4-8" },
            "verify_failures_before": 3,
            "turns_before_escalation": 7,
            "cost": { "actual_cost_usd": 0.04, "dollars_saved_usd": 0.67 },
        });
        let notice = escalation_receipt_notice(&receipt);
        assert_eq!(
            notice,
            concat!(
                "Escalated verification repair to anthropic/claude-opus-4-8 ",
                "after 3 failed verify runs. Stayed cheap for 7 turns. ",
                "Estimated savings vs all-frontier: $0.6700."
            )
        );
    }

    #[test]
    fn singular_run_and_turn_grammar() {
        let receipt = json!({
            "to_model": { "provider": "anthropic", "model": "claude-opus-4-8" },
            "verify_failures_before": 1,
            "turns_before_escalation": 1,
            "cost": { "actual_cost_usd": 0.02 },
        });
        let notice = escalation_receipt_notice(&receipt);
        assert_eq!(
            notice,
            concat!(
                "Escalated verification repair to anthropic/claude-opus-4-8 ",
                "after 1 failed verify run. Stayed cheap for 1 turn. ",
                "Session cost so far: $0.0200."
            )
        );
    }

    #[test]
    fn omits_zero_turns_and_zero_savings() {
        let receipt = json!({
            "to_model": { "model": "claude-opus-4-8" },
            "verify_failures_before": 2,
            "turns_before_escalation": 0,
            "cost": { "dollars_saved_usd": 0.0, "actual_cost_usd": 0.03 },
        });
        let notice = escalation_receipt_notice(&receipt);
        assert_eq!(
            notice,
            concat!(
                "Escalated verification repair to claude-opus-4-8 ",
                "after 2 failed verify runs. Session cost so far: $0.0300."
            )
        );
    }

    #[test]
    fn failed_edit_recovery_is_honest_without_a_git_checkpoint() {
        let (transcript, status) =
            failed_turn_edit_recovery_notice(&["src/lib.rs".to_string()], None);

        assert!(transcript.contains("- src/lib.rs"), "{transcript}");
        assert!(transcript.contains("The changes are still in your working tree"));
        assert!(transcript.contains("/review"), "{transcript}");
        assert!(transcript.contains("No whole-turn checkpoint is available"));
        assert!(!transcript.contains("/checkpoint revert"));
        assert!(status.contains("no checkpoint is available"), "{status}");
    }
}
