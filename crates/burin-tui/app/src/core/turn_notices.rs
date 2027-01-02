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
mod edit_recovery_notice_tests {
    use super::failed_turn_edit_recovery_notice;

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
