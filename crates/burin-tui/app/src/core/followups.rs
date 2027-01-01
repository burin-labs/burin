use burin_tui_util::path_segment::is_safe_path_segment;
use std::io::Write;
use std::path::Path;

use burin_tui_headless::completion_verdict::{completion_from_receipt, Completion};
use burin_tui_session_core::with_other_model;
use burin_tui_state::{MessageRole, TimelineItem, TimelineKind, TimelineStore, ToolCallEntry};
use serde_json::{json, Value};
use time::{format_description::well_known::Rfc3339, OffsetDateTime};

const MAX_FOLLOW_UPS: usize = 3;
const FOLLOW_UP_METRICS_SCHEMA_VERSION: u8 = 1;

pub const FOLLOW_UP_METRICS_RELATIVE_PATH: &str = ".burin/followups.ndjson";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FollowUpKind {
    FailedVerification,
    Todo,
    UntestedChange,
}

impl FollowUpKind {
    fn as_str(self) -> &'static str {
        match self {
            Self::FailedVerification => "failed_verification",
            Self::Todo => "todo",
            Self::UntestedChange => "untested_change",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FollowUpSuggestion {
    pub kind: FollowUpKind,
    pub label: String,
    pub prompt: String,
    pub evidence: String,
}

impl FollowUpSuggestion {
    fn new(
        kind: FollowUpKind,
        label: impl Into<String>,
        prompt: impl Into<String>,
        evidence: impl Into<String>,
    ) -> Self {
        Self {
            kind,
            label: truncate_chars(&label.into(), 52),
            prompt: prompt.into(),
            evidence: evidence.into(),
        }
    }
}

pub fn generate_follow_up_suggestions(timeline: &TimelineStore) -> Vec<FollowUpSuggestion> {
    let items = latest_turn_items(timeline);
    let mut suggestions = Vec::new();

    push_unique(&mut suggestions, failed_verification_suggestion(items));
    push_unique(&mut suggestions, todo_suggestion(items));
    push_unique(&mut suggestions, changed_but_untested_suggestion(items));

    suggestions.truncate(MAX_FOLLOW_UPS);
    suggestions
}

fn latest_turn_items(timeline: &TimelineStore) -> &[TimelineItem] {
    let items = timeline.items();
    let start = items
        .iter()
        .rposition(|item| {
            matches!(
                &item.kind,
                TimelineKind::Message(message) if message.role == MessageRole::User
            )
        })
        .unwrap_or(0);
    &items[start..]
}

fn push_unique(suggestions: &mut Vec<FollowUpSuggestion>, next: Option<FollowUpSuggestion>) {
    let Some(next) = next else {
        return;
    };
    if suggestions
        .iter()
        .any(|existing| existing.prompt == next.prompt || existing.label == next.label)
    {
        return;
    }
    suggestions.push(next);
}

fn failed_verification_suggestion(items: &[TimelineItem]) -> Option<FollowUpSuggestion> {
    let (failed_index, failed) =
        items
            .iter()
            .enumerate()
            .rev()
            .find_map(|(index, item)| match &item.kind {
                TimelineKind::ToolCall(entry)
                    if entry.status == burin_tui_state::ToolStatus::Error
                        && is_verification_tool(entry) =>
                {
                    Some((index, entry))
                }
                _ => None,
            })?;
    let failed_kind = verification_kind(failed);
    if items.iter().skip(failed_index + 1).any(|item| {
        matches!(
            &item.kind,
            TimelineKind::ToolCall(entry)
                if entry.status == burin_tui_state::ToolStatus::Ok
                    && is_verification_tool(entry)
                    && verification_kind(entry) == failed_kind
        )
    }) {
        return None;
    }
    let command = entry_command(failed);
    let evidence = non_empty_preview(failed).unwrap_or_else(|| command.clone());
    let label = if looks_like_ci_signal(&command) || looks_like_ci_signal(&evidence) {
        burin_tui_util::localization::translate("Inspect failing CI").to_string()
    } else {
        burin_tui_util::localized_format!("Fix {}", failing_command_label(&command))
    };
    let prompt = format!(
        "Investigate and fix the failed `{command}` run from the previous turn. \
         Start from this captured signal: {evidence}. Rerun `{command}` before finishing."
    );
    Some(FollowUpSuggestion::new(
        FollowUpKind::FailedVerification,
        label,
        prompt,
        evidence,
    ))
}

/// A deterministic, fact-derived convergence signal for the just-finished turn,
/// rendered as a muted turn-end notice.
///
/// Unlike the LLM sitrep, this never blocks or bills the turn and never
/// hallucinates. It is the honest counter to a model that declares "done" in
/// prose while verification is red or absent, and it replaces the bare
/// "Agent edited N files" notice with a convergence verdict. Returns `None` for
/// trivial turns (no edits and no verification) so ordinary Q&A is never
/// cluttered. `edited_paths` is every path the turn is known to have changed;
/// `unlisted_changes` says a command may have changed others too.
///
/// `completion_receipt` is the completion gate's receipt for this turn. When
/// the gate reached a verdict, that verdict is the answer and the transcript
/// only supplies a command label: the gate can run the declared verifier
/// itself, which leaves no verify row, and a verdict rebuilt from rows then
/// contradicted the one the gate reached (bc#9351). Without a receipt the
/// notice reads the transcript: whether the last verification run passed,
/// failed, or never happened after edits.
pub(in crate::core) fn turn_convergence_notice(
    timeline: &TimelineStore,
    edited_paths: &[String],
    unlisted_changes: bool,
    completion_receipt: Option<&Value>,
) -> Option<String> {
    let items = latest_turn_items(timeline);

    let last_verify = items
        .iter()
        .enumerate()
        .rev()
        .find_map(|(index, item)| match &item.kind {
            TimelineKind::ToolCall(entry)
                if is_verification_tool(entry)
                    && matches!(
                        entry.status,
                        burin_tui_state::ToolStatus::Ok | burin_tui_state::ToolStatus::Error
                    ) =>
            {
                Some((index, entry))
            }
            _ => None,
        });

    let last_edit_index =
        items
            .iter()
            .enumerate()
            .rev()
            .find_map(|(index, item)| match &item.kind {
                TimelineKind::ToolCall(entry)
                    if entry.status == burin_tui_state::ToolStatus::Ok
                        && is_edit_artifact(entry) =>
                {
                    Some(index)
                }
                _ => None,
            });

    // A terminal verification is authoritative only if no edit landed after it
    // (an edit after the last verify leaves the result stale → unverified).
    let fresh_verify = last_verify.filter(|(verify_index, _)| {
        last_edit_index.is_none_or(|edit_index| edit_index <= *verify_index)
    });
    let changed = !edited_paths.is_empty() || last_edit_index.is_some();

    if let Some(receipt) = completion_receipt {
        // A stop the provider caused has its own notice, and nothing here was
        // left to check.
        if !changed
            && receipt.pointer("/terminal/owner").and_then(Value::as_str) == Some("provider")
        {
            return None;
        }
        let verdict = completion_from_receipt(receipt);
        if verdict.is_none_or(|verdict| !verdict.stop_decision_reported || verdict.rejected) {
            // A turn stopped at a limit has no decision, but may name a red check.
            if let Some(command) = receipt_failed_check(receipt)
                .filter(|_| !verdict.is_some_and(|verdict| verdict.rejected))
            {
                return Some(with_edited_file_list(
                    verify_failed_headline(&command),
                    edited_paths,
                ));
            }
            let message = if verdict.is_some_and(|verdict| verdict.stop_decision_reported)
                && receipt.get("gate_reason").and_then(Value::as_str)
                    == Some("required_checks_failed")
            {
                with_other_model(burin_tui_util::localization::translate(
                    "✗ Not finished: the repository's pre-commit checks refused this change.",
                ))
            } else {
                burin_tui_util::localization::translate(
                    "⚠ Not finished: the completion checks did not establish a result.",
                )
                .into()
            };
            return Some(with_edited_file_list(message, edited_paths));
        }
        if let Some(verdict) = verdict {
            // A completion verdict answers whether the turn satisfied the
            // request; it does not independently verify the work. The command
            // rows already show any checks that actually ran.
            if verdict.completion == Completion::Complete {
                return None;
            }
            let command = receipt_failed_check(receipt)
                .or_else(|| receipt_verify_command(receipt))
                .or_else(|| fresh_verify.map(|(_, entry)| entry_command(entry)));
            let headline = match (verdict.completion, command) {
                (Completion::Complete, _) => unreachable!("handled above"),
                (Completion::Incomplete, Some(command)) => verify_failed_headline(&command),
                (Completion::Incomplete, None) => {
                    with_other_model(burin_tui_util::localization::translate(
                        "✗ Verification failed — fix before relying on this turn.",
                    ))
                }
                (Completion::Unverified, _) => {
                    if !changed && verdict.saw_write != Some(true) {
                        return verdict.rejected.then(|| {
                            burin_tui_util::localization::translate(
                                "⚠ Not finished: the completion checks did not establish a result.",
                            )
                            .into()
                        });
                    }
                    unverified_headline(edited_paths, unlisted_changes)
                }
            };
            return Some(with_edited_file_list(headline, edited_paths));
        }
    }

    if let Some((_, entry)) = fresh_verify {
        if entry.status == burin_tui_state::ToolStatus::Ok {
            return None;
        }
        let headline = verify_failed_headline(&entry_command(entry));
        return Some(with_edited_file_list(headline, edited_paths));
    }

    if changed {
        return Some(with_edited_file_list(
            unverified_headline(edited_paths, unlisted_changes),
            edited_paths,
        ));
    }

    None
}

fn todo_suggestion(items: &[TimelineItem]) -> Option<FollowUpSuggestion> {
    for item in items.iter().rev() {
        match &item.kind {
            TimelineKind::ToolCall(entry) => {
                if let Some(detail) = entry.detail_preview.as_deref() {
                    if let Some((path, todo)) = todo_from_diff(detail) {
                        let prompt = format!(
                            "Resolve the TODO left in `{path}` during the previous turn: {todo}"
                        );
                        return Some(FollowUpSuggestion::new(
                            FollowUpKind::Todo,
                            burin_tui_util::localized_format!(
                                "Resolve TODO in {path}",
                                path = path
                            ),
                            prompt,
                            todo,
                        ));
                    }
                }
            }
            TimelineKind::Message(message) if message.role == MessageRole::Assistant => {
                if let Some(todo) = todo_from_text(&message.text) {
                    let prompt =
                        format!("Resolve the TODO called out in the previous response: {todo}");
                    return Some(FollowUpSuggestion::new(
                        FollowUpKind::Todo,
                        burin_tui_util::localization::translate("Resolve previous TODO"),
                        prompt,
                        todo,
                    ));
                }
            }
            _ => {}
        }
    }
    None
}

fn changed_but_untested_suggestion(items: &[TimelineItem]) -> Option<FollowUpSuggestion> {
    let mut edited_paths = Vec::new();
    let mut last_edit_index = None;

    for (index, item) in items.iter().enumerate() {
        let TimelineKind::ToolCall(entry) = &item.kind else {
            continue;
        };
        if entry.status != burin_tui_state::ToolStatus::Ok || !is_edit_artifact(entry) {
            continue;
        }
        last_edit_index = Some(index);
        if let Some(path) = edited_path(entry) {
            push_dedup_path(&mut edited_paths, path);
        }
    }

    let last_edit_index = last_edit_index?;
    if items
        .iter()
        .skip(last_edit_index + 1)
        .any(|item| matches!(&item.kind, TimelineKind::ToolCall(entry) if entry.status == burin_tui_state::ToolStatus::Ok && is_verification_tool(entry)))
    {
        return None;
    }

    let evidence = if edited_paths.is_empty() {
        burin_tui_util::localization::translate(
            "file edits completed without a later verification run",
        )
        .to_string()
    } else {
        burin_tui_util::localized_format!(
            "{} edited without a later verification run",
            path_list(&edited_paths)
        )
    };
    let target = if edited_paths.is_empty() {
        "the files changed in the previous turn".to_string()
    } else {
        path_list(&edited_paths)
    };
    Some(FollowUpSuggestion::new(
        FollowUpKind::UntestedChange,
        burin_tui_util::localization::translate("Verify previous edits"),
        format!(
            "Run focused verification for {target}. Choose the smallest relevant command, \
             fix any failures, and report the result."
        ),
        evidence,
    ))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum FollowUpMetricEvent {
    Shown,
    Accepted,
    Dismissed,
}

impl FollowUpMetricEvent {
    fn as_str(self) -> &'static str {
        match self {
            Self::Shown => "shown",
            Self::Accepted => "accepted",
            Self::Dismissed => "dismissed",
        }
    }
}

pub(super) fn append_follow_up_metric(
    project_root: &str,
    session_id: Option<&str>,
    event: FollowUpMetricEvent,
    suggestions: &[FollowUpSuggestion],
    accepted_index: Option<usize>,
) -> Result<(), String> {
    if suggestions.is_empty() {
        return Ok(());
    }
    let Some(session_id) = session_id.filter(|id| is_safe_path_segment(id)) else {
        return Ok(());
    };
    let path = Path::new(project_root).join(FOLLOW_UP_METRICS_RELATIVE_PATH);
    burin_tui_util::burin_dir::ensure_project_burin_dir(project_root).map_err(|error| {
        burin_tui_util::localized_format!(
            "Could not create follow-up metrics directory: {error}",
            error = error
        )
    })?;
    let ts = OffsetDateTime::now_utc()
        .format(&Rfc3339)
        .unwrap_or_else(|_| "1970-01-01T00:00:00Z".to_string());
    let accepted_kind = accepted_index
        .and_then(|index| suggestions.get(index))
        .map(|suggestion| suggestion.kind.as_str());
    let suggestion_kinds = suggestions
        .iter()
        .map(|suggestion| suggestion.kind.as_str())
        .collect::<Vec<_>>();
    let entry = json!({
        "schema_version": FOLLOW_UP_METRICS_SCHEMA_VERSION,
        "ts": ts,
        "session_id": session_id,
        "source": "tui",
        "event": event.as_str(),
        "suggestion_count": suggestions.len(),
        "suggestion_kinds": suggestion_kinds,
        "accepted_index": accepted_index,
        "accepted_kind": accepted_kind,
        "burin_version": burin_tui_util::product_info::version(),
    });
    let mut file = burin_tui_util::private_state::open_private_append(&path).map_err(|error| {
        burin_tui_util::localized_format!(
            "Could not open follow-up metrics log: {error}",
            error = error
        )
    })?;
    let line = serde_json::to_string(&entry).map_err(|error| {
        burin_tui_util::localized_format!(
            "Could not encode follow-up metric: {error}",
            error = error
        )
    })?;
    writeln!(file, "{line}").map_err(|error| {
        burin_tui_util::localized_format!(
            "Could not append follow-up metric: {error}",
            error = error
        )
    })
}

fn is_verification_tool(entry: &ToolCallEntry) -> bool {
    if !is_command_tool(&entry.name) {
        return false;
    }
    let haystack = tool_signal_text(entry);
    [
        " test ",
        "cargo test",
        "swift test",
        "pnpm test",
        "npm test",
        "pytest",
        "vitest",
        " check ",
        "cargo check",
        "typecheck",
        " lint ",
        "swiftlint",
        " build ",
        "cargo build",
        "swift build",
        "gh pr checks",
        "gh run",
        " ci ",
    ]
    .iter()
    .any(|needle| haystack.contains(needle))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum VerificationKind {
    Test,
    Lint,
    Build,
    Check,
    Ci,
    Other,
}

fn verification_kind(entry: &ToolCallEntry) -> VerificationKind {
    let text = tool_signal_text(entry);
    if looks_like_ci_signal(&text) {
        VerificationKind::Ci
    } else if text.contains(" test ") || text.contains("cargo test") || text.contains("pytest") {
        VerificationKind::Test
    } else if text.contains(" lint ") || text.contains("swiftlint") {
        VerificationKind::Lint
    } else if text.contains(" build ")
        || text.contains("cargo build")
        || text.contains("swift build")
    {
        VerificationKind::Build
    } else if text.contains(" check ") || text.contains("typecheck") || text.contains("cargo check")
    {
        VerificationKind::Check
    } else {
        VerificationKind::Other
    }
}

fn tool_signal_text(entry: &ToolCallEntry) -> String {
    format!(
        " {} {} {} ",
        entry.name,
        entry.input_preview.as_deref().unwrap_or_default(),
        entry.output_preview.as_deref().unwrap_or_default()
    )
    .to_ascii_lowercase()
}

fn is_command_tool(name: &str) -> bool {
    let name = name.trim().to_ascii_lowercase();
    matches!(
        name.as_str(),
        "run" | "shell" | "exec" | "bash" | "process.exec" | "terminal" | "command"
    )
}

fn is_edit_artifact(entry: &ToolCallEntry) -> bool {
    if entry
        .detail_preview
        .as_deref()
        .is_some_and(|detail| detail.contains("\n+++") || detail.starts_with("+++"))
    {
        return true;
    }
    let name = entry.name.trim().to_ascii_lowercase();
    matches!(
        name.as_str(),
        "edit" | "write" | "apply_patch" | "patch" | "replace" | "create"
    )
}

fn entry_command(entry: &ToolCallEntry) -> String {
    entry
        .input_preview
        .as_deref()
        .filter(|text| !text.trim().is_empty())
        .unwrap_or(&entry.name)
        .trim()
        .to_string()
}

fn non_empty_preview(entry: &ToolCallEntry) -> Option<String> {
    entry
        .output_preview
        .as_deref()
        .or(entry.input_preview.as_deref())
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .map(|text| truncate_chars(text, 180))
}

/// Neutral label for a verification command in a notice that may report either
/// outcome: the command as it actually ran, truncated for one line. Outcome
/// words belong in the surrounding sentence, never in this label — see
/// [`failing_command_label`] for the failure-only phrasing.
fn verified_command_label(command: &str) -> String {
    truncate_chars(command, 48)
}

fn verify_failed_headline(command: &str) -> String {
    with_other_model(&burin_tui_util::localized_format!(
        "✗ Verify failed: `{command}` — fix before relying on this turn.",
        command = verified_command_label(command)
    ))
}

fn receipt_failed_check(receipt: &Value) -> Option<String> {
    receipt_command(receipt, "/failed_check")
}

/// The verifier the completion gate held this turn to, when one was declared.
fn receipt_verify_command(receipt: &Value) -> Option<String> {
    receipt_command(receipt, "/product_session/declared_verify_command")
}

fn receipt_command(receipt: &Value, pointer: &str) -> Option<String> {
    receipt
        .pointer(pointer)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|command| !command.is_empty())
        .map(str::to_string)
}

/// States a count only when one was measured: every change this turn is listed.
fn unverified_headline(edited_paths: &[String], unlisted_changes: bool) -> String {
    if edited_paths.is_empty() || unlisted_changes {
        return burin_tui_util::localization::translate(
            "⚠ Files changed; not verified. Run a check or /review to inspect.",
        )
        .into();
    }
    let count = edited_paths.len();
    burin_tui_util::localized_format!(
        "⚠ Files changed: {count}; not verified. Run a check or /review to inspect.",
        count = count,
    )
}

/// Failure-only phrasing for a command, used where the sentence already commits
/// to a failure (a `Fix …` follow-up label). Every branch bakes in "failing" or
/// "failed", so this must never reach a success or outcome-neutral sentence.
fn failing_command_label(command: &str) -> String {
    let lower = command.to_ascii_lowercase();
    if lower.contains("test") {
        burin_tui_util::localization::translate("failing tests").to_string()
    } else if lower.contains("lint") {
        burin_tui_util::localization::translate("failing lint").to_string()
    } else if lower.contains("build") {
        burin_tui_util::localization::translate("failing build").to_string()
    } else if lower.contains("check") || lower.contains("typecheck") {
        burin_tui_util::localization::translate("failing checks").to_string()
    } else {
        burin_tui_util::localized_format!("failed `{}`", truncate_chars(command, 24))
    }
}

fn looks_like_ci_signal(text: &str) -> bool {
    let lower = text.to_ascii_lowercase();
    lower.contains("gh pr checks")
        || lower.contains("gh run")
        || lower.contains("github action")
        || lower.contains(" ci ")
}

fn todo_from_diff(diff: &str) -> Option<(String, String)> {
    let mut current_path = None;
    for raw in diff.lines() {
        if let Some(path) = diff_path(raw) {
            current_path = Some(path);
            continue;
        }
        let Some(added) = raw.strip_prefix('+') else {
            continue;
        };
        if raw.starts_with("+++") {
            continue;
        }
        if let Some(todo) = todo_from_line(added) {
            return Some((
                current_path.unwrap_or_else(|| "edited file".to_string()),
                todo,
            ));
        }
    }
    None
}

fn todo_from_text(text: &str) -> Option<String> {
    text.lines().find_map(todo_from_line)
}

fn todo_from_line(line: &str) -> Option<String> {
    let lower = line.to_ascii_lowercase();
    let marker = ["todo", "fixme"]
        .iter()
        .filter_map(|marker| lower.find(marker).map(|index| (index, *marker)))
        .min_by_key(|(index, _)| *index)?;
    let after_marker = &line[marker.0 + marker.1.len()..];
    let cleaned = after_marker
        .trim_start_matches(|ch: char| ch == ':' || ch == '-' || ch.is_whitespace())
        .trim();
    if cleaned.is_empty() {
        Some(truncate_chars(line.trim(), 160))
    } else {
        Some(truncate_chars(cleaned, 160))
    }
}

fn edited_path(entry: &ToolCallEntry) -> Option<String> {
    if let Some(detail) = entry.detail_preview.as_deref() {
        for raw in detail.lines() {
            if let Some(path) = diff_path(raw) {
                return Some(path);
            }
        }
    }
    entry
        .input_preview
        .as_deref()
        .and_then(path_from_input_preview)
}

fn diff_path(raw: &str) -> Option<String> {
    let candidate = raw.strip_prefix("+++ ")?;
    let candidate = candidate.trim();
    if candidate == "/dev/null" {
        return None;
    }
    Some(
        candidate
            .strip_prefix("b/")
            .unwrap_or(candidate)
            .trim_matches('"')
            .to_string(),
    )
    .filter(|path| !path.is_empty())
}

fn path_from_input_preview(preview: &str) -> Option<String> {
    let path = preview
        .split(", ")
        .next()
        .unwrap_or(preview)
        .split_whitespace()
        .next()
        .unwrap_or("")
        .trim_matches(['`', '"', '\'']);
    if path.is_empty() || path.starts_with('-') {
        return None;
    }
    let looks_path_like = path.contains('/')
        || path.contains('\\')
        || path.contains('.')
        || path.ends_with(".swift")
        || path.ends_with(".rs")
        || path.ends_with(".ts")
        || path.ends_with(".tsx");
    looks_path_like.then(|| path.to_string())
}

fn push_dedup_path(paths: &mut Vec<String>, path: String) {
    if paths.iter().any(|existing| existing == &path) {
        return;
    }
    paths.push(path);
}

fn path_list(paths: &[String]) -> String {
    let mut visible = paths.iter().take(3).cloned().collect::<Vec<_>>();
    if paths.len() > visible.len() {
        visible.push(burin_tui_util::localized_format!(
            "{} more",
            paths.len() - visible.len()
        ));
    }
    visible.join(", ")
}

fn with_edited_file_list(headline: String, paths: &[String]) -> String {
    if paths.is_empty() {
        return headline;
    }
    let files = paths
        .iter()
        .map(|path| format!("- {path}"))
        .collect::<Vec<_>>()
        .join("\n");
    burin_tui_util::localized_format!(
        "{headline}\nEdited files:\n{files}",
        headline = headline,
        files = files
    )
}

fn truncate_chars(value: &str, max_chars: usize) -> String {
    if value.chars().count() <= max_chars {
        return value.to_string();
    }
    let head: String = value.chars().take(max_chars.saturating_sub(1)).collect();
    format!("{head}...")
}

#[cfg(test)]
mod tests {
    use super::*;
    use burin_tui_state::{MessageRole, TimelineStore, ToolStatus};

    #[test]
    fn surfaces_failed_test_from_latest_turn() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::User, "fix parser");
        timeline.begin_tool_call("run-1", "run");
        timeline.set_tool_input_preview("run-1", "cargo test -p parser");
        timeline.finish_tool_call(
            "run-1",
            ToolStatus::Error,
            Some("failures: parses_nested_comments".into()),
        );
        timeline.append_message(MessageRole::Assistant, "The test is still failing.");

        let suggestions = generate_follow_up_suggestions(&timeline);

        assert_eq!(suggestions.len(), 1);
        assert_eq!(suggestions[0].label, "Fix failing tests");
        assert!(suggestions[0].prompt.contains("cargo test -p parser"));
        assert!(suggestions[0].prompt.contains("parses_nested_comments"));
    }

    #[test]
    fn surfaces_todo_added_in_edit_diff() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::User, "add the button");
        timeline.begin_tool_call("edit-1", "edit");
        timeline.set_tool_detail_preview(
            "edit-1",
            "--- a/src/app.rs\n+++ b/src/app.rs\n@@\n+// TODO: wire accept-rate telemetry",
        );
        timeline.finish_tool_call("edit-1", ToolStatus::Ok, Some("edited src/app.rs".into()));
        timeline.append_message(MessageRole::Assistant, "Implemented the button.");

        let suggestions = generate_follow_up_suggestions(&timeline);

        assert_eq!(suggestions.len(), 2);
        assert_eq!(suggestions[0].label, "Resolve TODO in src/app.rs");
        assert!(suggestions[0].prompt.contains("wire accept-rate telemetry"));
        assert_eq!(suggestions[1].label, "Verify previous edits");
    }

    #[test]
    fn surfaces_changed_files_without_later_verification() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::User, "fix layout");
        timeline.begin_tool_call("edit-1", "edit");
        timeline.set_tool_detail_preview(
            "edit-1",
            "--- a/src/view.rs\n+++ b/src/view.rs\n@@\n-old\n+new",
        );
        timeline.finish_tool_call("edit-1", ToolStatus::Ok, Some("edited src/view.rs".into()));
        timeline.append_message(MessageRole::Assistant, "Done.");

        let suggestions = generate_follow_up_suggestions(&timeline);

        assert_eq!(suggestions.len(), 1);
        assert_eq!(suggestions[0].label, "Verify previous edits");
        assert!(suggestions[0].prompt.contains("src/view.rs"));
    }

    #[test]
    fn passing_verification_is_already_visible_in_the_command_row() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::User, "add the health route");
        timeline.begin_tool_call("run-1", "run");
        timeline.set_tool_input_preview("run-1", "cargo test -p api");
        timeline.finish_tool_call(
            "run-1",
            ToolStatus::Ok,
            Some("test result: ok. 7 passed".into()),
        );
        assert_eq!(turn_convergence_notice(&timeline, &[], false, None), None);
    }

    #[test]
    fn passing_checks_do_not_add_convergence_notices() {
        // Every `failing_command_label` branch ("test"/"lint"/"build"/"check"
        // and the `failed \`…\`` fallback) must stay out of a passing notice.
        for command in [
            "cargo test -p api",
            "pnpm run lint",
            "swift build",
            "pnpm run typecheck",
            // Exercises the `failed \`…\`` fallback branch too.
            "make ci",
        ] {
            let mut timeline = TimelineStore::new();
            timeline.append_message(MessageRole::User, "do the thing");
            timeline.begin_tool_call("run-1", "run");
            timeline.set_tool_input_preview("run-1", command);
            timeline.finish_tool_call("run-1", ToolStatus::Ok, Some("ok".into()));
            assert_eq!(
                turn_convergence_notice(&timeline, &[], false, None),
                None,
                "{command}"
            );
        }
    }

    #[test]
    fn convergence_notice_reports_failed_verification_over_done_prose() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::User, "fix parser");
        timeline.begin_tool_call("run-1", "run");
        timeline.set_tool_input_preview("run-1", "cargo test -p parser");
        timeline.finish_tool_call("run-1", ToolStatus::Error, Some("1 failed".into()));
        // Model falsely claims done — the deterministic notice must contradict it.
        timeline.append_message(MessageRole::Assistant, "All done, everything passes!");
        let notice = turn_convergence_notice(&timeline, &[], false, None).expect("notice");
        assert!(notice.starts_with("✗ Verify failed"), "got: {notice}");
    }

    #[test]
    fn a_turn_stopped_at_a_limit_names_the_check_that_still_fails() {
        let receipt = json!({
            "stop_decision": {"accepted": null},
            "gate_reason": "policy_budget",
            "failed_check": "cargo test -p parser",
            "product_session": {"saw_write": true}
        });
        let notice = turn_convergence_notice(&TimelineStore::new(), &[], false, Some(&receipt))
            .expect("notice");
        assert!(
            notice.starts_with("✗ Verify failed: `cargo test -p parser`"),
            "got: {notice}"
        );
        assert!(notice.contains("type /model."), "got: {notice}");
    }

    #[test]
    fn edited_files_and_passing_checks_are_not_repeated_at_turn_end() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::User, "fix parser");
        timeline.begin_tool_call("edit-1", "edit");
        timeline.set_tool_input_preview("edit-1", "src/parser.rs, exact_patch");
        timeline.finish_tool_call("edit-1", ToolStatus::Ok, Some("Edited".into()));
        timeline.begin_tool_call("run-1", "run");
        timeline.set_tool_input_preview("run-1", "cargo test -p parser");
        timeline.finish_tool_call("run-1", ToolStatus::Ok, Some("7 passed".into()));

        assert_eq!(
            turn_convergence_notice(&timeline, &["src/parser.rs".to_string()], false, None),
            None
        );
    }

    #[test]
    fn convergence_notice_warns_on_edits_without_verification() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::User, "fix layout");
        timeline.begin_tool_call("edit-1", "edit");
        timeline.set_tool_detail_preview(
            "edit-1",
            "--- a/src/view.rs\n+++ b/src/view.rs\n@@\n-old\n+new",
        );
        timeline.finish_tool_call("edit-1", ToolStatus::Ok, Some("edited src/view.rs".into()));
        let notice = turn_convergence_notice(
            &timeline,
            &["src/view.rs".to_string(), "src/theme.rs".to_string()],
            false,
            None,
        )
        .expect("notice");
        assert!(
            notice.starts_with("⚠ Files changed: 2; not verified."),
            "got: {notice}"
        );
        assert!(notice.contains("- src/view.rs"), "got: {notice}");
        assert!(notice.contains("- src/theme.rs"), "got: {notice}");
    }

    #[test]
    fn convergence_notice_warns_when_edit_lands_after_passing_verify() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::User, "tweak then ship");
        timeline.begin_tool_call("run-1", "run");
        timeline.set_tool_input_preview("run-1", "cargo test");
        timeline.finish_tool_call("run-1", ToolStatus::Ok, Some("ok. 3 passed".into()));
        // An edit after the passing verify makes that result stale.
        timeline.begin_tool_call("edit-1", "edit");
        timeline.set_tool_detail_preview("edit-1", "--- a/src/x.rs\n+++ b/src/x.rs\n@@\n-a\n+b");
        timeline.finish_tool_call("edit-1", ToolStatus::Ok, Some("edited src/x.rs".into()));
        let notice = turn_convergence_notice(&timeline, &["src/x.rs".to_string()], false, None)
            .expect("notice");
        assert!(
            notice.starts_with("⚠"),
            "stale verify must warn, got: {notice}"
        );
    }

    /// The completion gate can run the declared verifier itself, so a turn it
    /// passed may have no verify row at all. The row-derived verdict then said
    /// "not verified" for a turn the gate had checked (bc#9351).
    #[test]
    fn passing_completion_judge_does_not_claim_that_work_was_verified() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::User, "make an edit and pause if blocked");
        timeline.begin_tool_call("edit-1", "edit");
        timeline.set_tool_detail_preview("edit-1", "--- a/src/p.rs\n+++ b/src/p.rs\n@@\n-a\n+b");
        timeline.finish_tool_call("edit-1", ToolStatus::Ok, Some("edited src/p.rs".into()));
        let receipt = json!({"stop_decision": {"accepted": true}, "gate_passed": true, "gate_reason": "document_write_without_project_verifier", "product_session": {"saw_write": true, "any_verification_ran": true, "declared_verifier_passed": false, "declared_verify_command": ""}});
        assert_eq!(
            turn_convergence_notice(&timeline, &["src/p.rs".into()], false, Some(&receipt)),
            None
        );
    }

    #[test]
    fn blocked_task_without_changes_is_not_a_failed_verification() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(
            MessageRole::User,
            "Find an issue and fix it, or explain the blocker",
        );
        timeline.begin_tool_call("run-1", "run");
        timeline.set_tool_input_preview("run-1", "gh issue list --repo example/project");
        timeline.finish_tool_call(
            "run-1",
            ToolStatus::Error,
            Some("GitHub configuration is inaccessible".into()),
        );
        let receipt = json!({
            "gate_passed": false,
            "gate_reason": "no_workspace_write",
            "stop_decision": {"accepted": true},
            "product_session": {"saw_write": false, "any_verification_ran": false, "declared_verify_command": ""}
        });
        assert_eq!(
            turn_convergence_notice(&timeline, &[], false, Some(&receipt)),
            None
        );
    }

    #[test]
    fn convergence_notice_follows_the_completion_gate_over_the_transcript() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::User, "fix the parser");
        timeline.begin_tool_call("edit-1", "edit");
        timeline.set_tool_detail_preview("edit-1", "--- a/src/p.rs\n+++ b/src/p.rs\n@@\n-a\n+b");
        timeline.finish_tool_call("edit-1", ToolStatus::Ok, Some("edited src/p.rs".into()));
        let edited = ["src/p.rs".to_string()];
        let receipt = |gate_passed: bool| {
            json!({
                "stop_decision": {"accepted": true},
                "gate_passed": gate_passed,
                "gate_reason": if gate_passed { "verified_after_write" } else { "failed_verification" },
                "product_session": {
                    "any_verification_ran": true,
                    "saw_write": true,
                    "declared_verify_command": "cargo test -p parser",
                },
            })
        };

        let without = turn_convergence_notice(&timeline, &edited, false, None).expect("notice");
        assert!(
            without.starts_with("⚠ Files changed: 1; not verified."),
            "{without}"
        );
        assert_eq!(
            turn_convergence_notice(&timeline, &edited, false, Some(&receipt(true))),
            None
        );
        let failed = turn_convergence_notice(&timeline, &edited, false, Some(&receipt(false)))
            .expect("notice");
        assert!(
            failed.starts_with("✗ Verify failed: `cargo test -p parser`"),
            "{failed}"
        );
    }

    fn verified_timeline() -> TimelineStore {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::User, "add the module");
        timeline.begin_tool_call("edit-1", "edit");
        timeline.set_tool_detail_preview("edit-1", "--- a/m.py\n+++ b/m.py\n@@\n-a\n+b");
        timeline.finish_tool_call("edit-1", ToolStatus::Ok, Some("edited m.py".into()));
        timeline.begin_tool_call("run-1", "run");
        timeline.set_tool_input_preview("run-1", "pytest -q");
        timeline.finish_tool_call("run-1", ToolStatus::Ok, Some("5 passed".into()));
        timeline
    }

    #[test]
    fn a_rejected_no_write_turn_surfaces_the_gate_without_rewriting_the_reply() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::User, "create result.txt and verify it");
        timeline.append_message(
            MessageRole::Assistant,
            "Created result.txt. All tests passed.",
        );
        let receipt = json!({
            "gate_passed": false,
            "gate_reason": "declared_verifier_missing",
            "stop_decision": {"accepted": false},
            "product_session": {"any_verification_ran": false, "saw_write": false},
        });
        let notice = turn_convergence_notice(&timeline, &[], false, Some(&receipt))
            .expect("rejected turn notice");
        assert_eq!(
            notice,
            "⚠ Not finished: the completion checks did not establish a result."
        );
        // The same model text is not a trigger. Only the producer's decision
        // distinguishes the negative from an accepted conversational turn.
        let mut accepted = receipt.clone();
        accepted["gate_passed"] = json!(true);
        accepted["stop_decision"]["accepted"] = json!(true);
        accepted["gate_reason"] = json!("no_write");
        assert_eq!(
            turn_convergence_notice(&timeline, &[], false, Some(&accepted)),
            None
        );
        // Out of credit is not a failed completion check: the provider's own
        // notice already said what happened, unless files changed before it.
        let mut provider_stop = receipt.clone();
        provider_stop["terminal"] = json!({"owner": "provider", "kind": "provider_error"});
        assert_eq!(
            turn_convergence_notice(&timeline, &[], false, Some(&provider_stop)),
            None
        );
    }

    fn gate_receipt(gate_passed: bool, gate_reason: &str) -> Value {
        json!({
            "stop_decision": {"accepted": gate_passed},
            "gate_passed": gate_passed,
            "gate_reason": gate_reason,
            "product_session": {"any_verification_ran": true, "saw_write": true},
        })
    }

    /// bc#9547: the transcript shows a passing verifier, but the repository's
    /// commit checks could not run. The gate's receipt decides: unverified.
    #[test]
    fn an_unmeasured_commit_check_reads_unverified_despite_a_green_verifier() {
        let receipt = gate_receipt(false, "required_checks_unmeasured");
        let notice = turn_convergence_notice(&verified_timeline(), &[], false, Some(&receipt))
            .expect("notice");
        assert!(notice.starts_with("⚠ Not finished:"), "got: {notice}");
    }

    /// bc#9547: the repository's commit checks refused the change. The turn
    /// reads not finished, whatever the transcript scan saw.
    #[test]
    fn a_refused_commit_check_reads_not_finished() {
        let receipt = gate_receipt(false, "required_checks_failed");
        let notice = turn_convergence_notice(&verified_timeline(), &[], false, Some(&receipt))
            .expect("notice");
        assert!(
            notice.starts_with("✗ Not finished: the repository's pre-commit checks refused"),
            "got: {notice}"
        );
    }

    /// A skipped instruction is not a failed check, and must not read as one.
    #[test]
    fn a_protocol_refusal_is_not_presented_as_a_verification_failure() {
        let receipt = gate_receipt(false, "unparsed_tool_markup");
        let notice = turn_convergence_notice(&verified_timeline(), &[], false, Some(&receipt))
            .expect("notice");
        assert!(notice.starts_with("⚠ Not finished:"), "got: {notice}");
        assert!(!notice.contains("Verif"), "got: {notice}");
    }

    #[test]
    fn the_tui_projects_every_shared_stop_decision_without_another_veto() {
        let table: Value = serde_json::from_slice(
            &std::fs::read(
                std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
                    .join("../../../spec/completion-receipt-verdicts.json"),
            )
            .expect("read shared receipt cases"),
        )
        .expect("decode shared receipt cases");
        let cases = table["cases"].as_array().expect("cases");
        assert!(!cases.is_empty());
        for case in cases {
            let notice = turn_convergence_notice(
                &verified_timeline(),
                &["m.py".into()],
                false,
                Some(&case["receipt"]),
            );
            let refused_or_unreported = case["stop_reported"].as_bool() != Some(true)
                || case["rejected"].as_bool() == Some(true);
            assert_eq!(
                notice
                    .as_deref()
                    .is_some_and(|text| text.contains("Not finished:")),
                refused_or_unreported,
                "{}: {notice:?}",
                case["name"],
            );
        }
    }

    /// A passing receipt adds no claim beyond the existing check row.
    #[test]
    fn a_passing_receipt_keeps_the_scanned_verdict() {
        let receipt = gate_receipt(true, "verified_after_write");
        assert_eq!(
            turn_convergence_notice(&verified_timeline(), &[], false, Some(&receipt)),
            None
        );
    }

    /// A passing receipt on a turn that edited nothing claims nothing. The
    /// shape of a dogfood session: a read-only `run`, then a reply saying the
    /// fix, the test, and the PR were all still missing, rendered as
    /// "✓ Verified — the completion check passed."
    #[test]
    fn a_passing_receipt_on_a_turn_without_edits_is_not_verified() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::User, "fix it, rerun the test, and open the PR");
        timeline.begin_tool_call("run-1", "run");
        timeline.set_tool_input_preview(
            "run-1",
            "git status --short && sed -n '1,105p' scripts/lib/eval-trial-record.harn && rg -n 'raw_tool_calls|tool_calls' scripts/lib/eval-*.harn | head -90",
        );
        timeline.finish_tool_call(
            "run-1",
            ToolStatus::Ok,
            Some("M scripts/tests/t.harn".into()),
        );
        timeline.append_message(
            MessageRole::Assistant,
            "I have not fixed it, rerun the test, or opened the PR.",
        );
        let receipt = gate_receipt(true, "verified_after_write");
        assert_eq!(
            turn_convergence_notice(
                &timeline,
                &["scripts/tests/t.harn".into()],
                false,
                Some(&receipt)
            ),
            None
        );
    }

    #[test]
    fn convergence_notice_silent_on_trivial_turn() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::User, "what does this function do?");
        timeline.append_message(MessageRole::Assistant, "It parses the config.");
        assert_eq!(turn_convergence_notice(&timeline, &[], false, None), None);
    }

    #[test]
    fn clean_turn_emits_nothing() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::User, "fix layout");
        timeline.begin_tool_call("edit-1", "edit");
        timeline.set_tool_detail_preview(
            "edit-1",
            "--- a/src/view.rs\n+++ b/src/view.rs\n@@\n-old\n+new",
        );
        timeline.finish_tool_call("edit-1", ToolStatus::Ok, Some("edited src/view.rs".into()));
        timeline.begin_tool_call("run-1", "run");
        timeline.set_tool_input_preview("run-1", "cargo test -p burin-tui-app view");
        timeline.finish_tool_call("run-1", ToolStatus::Ok, Some("ok".into()));
        timeline.append_message(MessageRole::Assistant, "Done.");

        assert!(generate_follow_up_suggestions(&timeline).is_empty());
    }

    #[test]
    fn failed_test_followed_by_success_emits_nothing() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::User, "fix parser");
        timeline.begin_tool_call("run-1", "run");
        timeline.set_tool_input_preview("run-1", "cargo test -p parser");
        timeline.finish_tool_call(
            "run-1",
            ToolStatus::Error,
            Some("failures: parses_nested_comments".into()),
        );
        timeline.begin_tool_call("run-2", "run");
        timeline.set_tool_input_preview("run-2", "cargo test -p parser");
        timeline.finish_tool_call("run-2", ToolStatus::Ok, Some("ok".into()));
        timeline.append_message(MessageRole::Assistant, "Fixed and verified.");

        assert!(generate_follow_up_suggestions(&timeline).is_empty());
    }

    #[test]
    fn metric_log_tracks_accept_rate_without_prompt_or_evidence() {
        let dir = tempfile::tempdir().expect("tempdir");
        let suggestions = vec![FollowUpSuggestion::new(
            FollowUpKind::FailedVerification,
            "Fix failing tests",
            "Investigate secret failing command",
            "secret stack trace",
        )];

        append_follow_up_metric(
            &dir.path().to_string_lossy(),
            Some("session-1"),
            FollowUpMetricEvent::Accepted,
            &suggestions,
            Some(0),
        )
        .expect("append metric");

        let raw = std::fs::read_to_string(dir.path().join(FOLLOW_UP_METRICS_RELATIVE_PATH))
            .expect("metric log");
        assert!(!raw.contains("Investigate secret"));
        assert!(!raw.contains("secret stack trace"));
        let entry: serde_json::Value = serde_json::from_str(raw.trim()).expect("json");
        assert_eq!(entry["event"], "accepted");
        assert_eq!(entry["suggestion_count"], 1);
        assert_eq!(entry["accepted_index"], 0);
        assert_eq!(entry["accepted_kind"], "failed_verification");
        assert_eq!(entry["suggestion_kinds"][0], "failed_verification");
    }
}
