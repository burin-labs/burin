use std::fs::OpenOptions;
use std::io::Write;

use burin_tui_protocol::{
    DecodedPermissionRequest, PermissionHoldReason, PermissionOptionKind,
    PermissionRequestDiagnostic, PermissionRequestFields,
};
use burin_tui_render::{
    diff_preview_for_tool_input, ApprovalExecutionContext, ApprovalOption, ApprovalRequest,
};
use burin_tui_state::ToolResultSpool;
use burin_tui_util::secret_redaction::redact_secrets_in_text;
use burin_tui_util::text::{compact_preview_line, compact_preview_lines};
use serde_json::Value;

use crate::core::app::App;

/// Build an [`ApprovalRequest`] view model from a `session/request_permission`
/// host request's params. The `(tool_name, request_id, raw_input)` extraction
/// is delegated to `protocol::decode_permission_request` — the single owner of
/// the permission-envelope decode (review finding #1443 #7) — so this modal
/// path and the fallback responder can never disagree. The tool name comes from
/// canonical ACP `toolCall.title`.
pub fn approval_request_from_params(
    params: &Value,
) -> Result<ApprovalRequest, PermissionRequestDiagnostic> {
    approval_request_from_params_with_reader(params, |_| None)
}

fn friendly_external_action_provider(provider: &str) -> String {
    match provider {
        "duffel" => "Duffel".to_string(),
        "google_workspace" => "Google".to_string(),
        value if !value.is_empty() => value.replace('_', " "),
        _ => "Connected service".to_string(),
    }
}

/// Build the value-free native review card for one governed service action.
///
/// This bypasses generic ACP fallback decoding because the Harn host request
/// already carries the typed action display contract. Reusable authority is
/// deliberately absent: external-action policy owns every grant lifecycle.
pub(in crate::core) fn external_action_approval_request(
    id: &Value,
    args: &Value,
) -> ApprovalRequest {
    let action = args.get("action").unwrap_or(&Value::Null);
    let display = action.get("display").unwrap_or(&Value::Null);
    let summary = display
        .get("summary")
        .and_then(Value::as_str)
        .or_else(|| args.get("command").and_then(Value::as_str))
        .filter(|value| !value.trim().is_empty())
        .unwrap_or("Review this connected-service action")
        .trim();
    let provider = action.get("provider").and_then(Value::as_str).unwrap_or("");
    let service = friendly_external_action_provider(provider);
    let mut context = vec![ApprovalExecutionContext::Service(service.clone())];
    let mut detail = Vec::new();
    if let Some(environment) = action.get("environment").and_then(Value::as_str) {
        let label = match environment {
            "test" => burin_tui_util::localization::translate("Test mode (no real purchase)"),
            "mock" => burin_tui_util::localization::translate("Mock mode"),
            "live" => burin_tui_util::localization::translate("Live mode"),
            other => other,
        };
        context.push(ApprovalExecutionContext::Environment(label.into()));
    }
    if let Some(spend) = action.get("external_spend") {
        if let (Some(currency), Some(amount_minor)) = (
            spend.get("currency").and_then(Value::as_str),
            spend.get("amount_minor").and_then(Value::as_i64),
        ) {
            context.push(ApprovalExecutionContext::MaximumExternalAmount(format!(
                "{currency} {}.{:02}",
                amount_minor / 100,
                amount_minor.unsigned_abs() % 100
            )));
        }
    }
    if let Some(disclosure) = action.get("protected_disclosure") {
        if let Some(classes) = disclosure.get("field_classes").and_then(Value::as_array) {
            let labels = classes
                .iter()
                .filter_map(Value::as_str)
                .map(|value| value.replace('_', " "))
                .collect::<Vec<_>>();
            if !labels.is_empty() {
                context.push(ApprovalExecutionContext::ProtectedInformation(
                    labels.join(", "),
                ));
            }
        }
        if let Some(recipient) = disclosure.get("recipient").and_then(Value::as_str) {
            context.push(ApprovalExecutionContext::Recipient(recipient.into()));
        }
        if let Some(purpose) = disclosure.get("purpose").and_then(Value::as_str) {
            context.push(ApprovalExecutionContext::Purpose(purpose.into()));
        }
    }
    for line in display
        .get("details")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
    {
        detail.push(line.to_string());
    }
    ApprovalRequest::with_options(
        format!("external-action-{id}"),
        format!("{service} action"),
        summary,
        vec![
            ApprovalOption::approve(
                "allow-once",
                burin_tui_util::localization::translate("Approve once"),
            )
            .with_accelerator('y'),
            ApprovalOption::deny(
                "reject-once",
                burin_tui_util::localization::translate("Deny"),
            )
            .with_accelerator('n'),
        ],
    )
    .with_execution_context(context)
    .with_detail(detail.join("\n"))
}

pub(in crate::core) fn approval_request_from_params_with_reader<F>(
    params: &Value,
    read_file: F,
) -> Result<ApprovalRequest, PermissionRequestDiagnostic>
where
    F: FnMut(&str) -> Option<String>,
{
    match burin_tui_protocol::decode_permission_request(params) {
        DecodedPermissionRequest::Valid(fields) => {
            Ok(approval_request_from_fields_with_reader(&fields, read_file))
        }
        DecodedPermissionRequest::Invalid(diagnostic) => Err(diagnostic),
    }
}

pub(in crate::core) fn approval_request_from_fields_with_reader<F>(
    fields: &PermissionRequestFields,
    read_file: F,
) -> ApprovalRequest
where
    F: FnMut(&str) -> Option<String>,
{
    let tool_name = if let Some(tool_name) = fields.tool_name.as_ref() {
        tool_name.clone()
    } else {
        "tool".to_string()
    };
    // A one-line action summary from the raw input, when present.
    let raw_input = fields.raw_input.as_ref();
    let diff_preview =
        raw_input.and_then(|input| diff_preview_for_tool_input(&tool_name, input, read_file));
    let mut summary = approval_summary(&tool_name, raw_input);
    if let Some(preview) = diff_preview.as_ref() {
        if preview.additions > 0 || preview.deletions > 0 {
            summary.push_str(&format!(", +{} -{}", preview.additions, preview.deletions));
        }
    }
    let locations = fields.locations.clone();
    let mut options: Vec<ApprovalOption> = fields
        .options
        .iter()
        .filter_map(|option| match option.kind {
            PermissionOptionKind::AllowOnce => Some(
                ApprovalOption::approve(option.option_id.clone(), option.name.clone())
                    .with_accelerator('y'),
            ),
            PermissionOptionKind::AllowAlways => Some(
                ApprovalOption::approve_remember(option.option_id.clone(), option.name.clone())
                    .with_accelerator('a'),
            ),
            PermissionOptionKind::RejectOnce => Some(
                ApprovalOption::deny(option.option_id.clone(), option.name.clone())
                    .with_accelerator('n'),
            ),
            PermissionOptionKind::RejectAlways => Some(
                ApprovalOption::deny_remember(option.option_id.clone(), option.name.clone())
                    .with_accelerator('d'),
            ),
            _ => None,
        })
        .collect();
    if !locations.is_empty()
        && !options
            .iter()
            .any(|option| option.grants && option.remember)
    {
        if let Some((index, allow_once_id)) = options
            .iter()
            .enumerate()
            .find(|(_, option)| option.grants && !option.remember)
            .map(|(index, option)| (index, option.id.clone()))
        {
            let label = if locations.len() == 1 {
                burin_tui_util::localization::translate("Approve this path")
            } else {
                burin_tui_util::localization::translate("Approve these paths")
            };
            options.insert(
                index + 1,
                ApprovalOption::approve_remember("burin-client-allow-paths", label)
                    .with_response_id(allow_once_id)
                    .with_accelerator('a'),
            );
        }
    }
    // A command card remembers its exact command, the same choice the command
    // gate offers when it is the only card.
    if locations.is_empty()
        && raw_input.is_some_and(|input| input.get("command").is_some_and(Value::is_string))
        && !options
            .iter()
            .any(|option| option.grants && option.remember)
    {
        if let Some((index, allow_once_id)) = options
            .iter()
            .enumerate()
            .find(|(_, option)| option.grants)
            .map(|(index, option)| (index, option.id.clone()))
        {
            options.insert(
                index + 1,
                ApprovalOption::approve_remember(
                    "burin-client-allow-session",
                    burin_tui_util::localization::translate("Allow for this session"),
                )
                .with_response_id(allow_once_id)
                .with_accelerator('a'),
            );
        }
    }
    let mut request =
        ApprovalRequest::with_options(fields.request_id.clone(), tool_name, summary, options)
            .with_locations(locations);
    if let Some(preview) = diff_preview {
        request = request.with_diff_preview(preview);
    } else if let Some(input) = raw_input {
        let mut context = Vec::new();
        if let Some(cwd) = input.get("cwd").and_then(Value::as_str) {
            context.push(ApprovalExecutionContext::WorkingDirectory(cwd.into()));
        }
        if let Some(commands) = input.get("commands").and_then(Value::as_array) {
            for (index, command) in commands.iter().enumerate() {
                if let Some(cwd) = command.get("cwd").and_then(Value::as_str) {
                    context.push(ApprovalExecutionContext::CommandDirectory {
                        index: index + 1,
                        path: cwd.into(),
                    });
                }
            }
        }
        if let Some(refusal) = input.get("refusal").and_then(Value::as_str) {
            context.push(ApprovalExecutionContext::Refusal(refusal.into()));
        }
        if !context.is_empty() {
            request = request.with_execution_context(context);
        }
    }
    // Prompt-injection security metadata (full tool description, rug-pull
    // signal, lethal-trifecta reason) is parsed once in the protocol crate;
    // surface it on the modal so reviewers see why a call is held and what the
    // model actually read.
    if fields.person_only.is_some() {
        request = request.for_the_person_only();
        // The short heading can omit fields. The detail pane scrolls through
        // Harn's full, masked copy of the arguments before the person answers.
        if let Some(input) = raw_input {
            request = request.with_detail(input.to_string());
        }
    }
    request.with_security_metadata(
        fields.tool_description.clone(),
        fields.tool_schema_changed,
        fields.risk_reason.as_ref().map(|reason| match reason {
            PermissionHoldReason::Policy(reason) => reason.clone(),
            PermissionHoldReason::Mode(mode) => burin_tui_util::localized_format!(
                "{mode} mode asks before every call to a connected server.",
                mode = mode_name(mode)
            ),
            PermissionHoldReason::ReviewerDeclined {
                rationale: Some(rationale),
            } => {
                burin_tui_util::localized_format!(
                    "The reviewer did not approve this: {rationale}",
                    rationale = rationale
                )
            }
            PermissionHoldReason::ReviewerDeclined { rationale: None } => {
                burin_tui_util::localization::translate("The reviewer did not approve this.")
                    .to_string()
            }
        }),
    )
}

/// A mode's name at the start of a sentence.
fn mode_name(mode: &str) -> String {
    let mut letters = mode.chars();
    letters
        .next()
        .map(|first| first.to_uppercase().chain(letters).collect())
        .unwrap_or_default()
}

/// A compact summary of a tool call's raw input for the modal header.
///
/// The tool is already named on the header line above this, so the summary is
/// only the concrete thing being decided. It used to re-prepend the tool name,
/// which is why the overlay opened with `run  run export PATH=...` (bc#8708).
pub(in crate::core) fn approval_summary(tool_name: &str, raw_input: Option<&Value>) -> String {
    let Some(input) = raw_input else {
        return burin_tui_state::activity_phrase(tool_name);
    };
    // Consent must retain the complete operation. The compact timeline preview
    // below deliberately truncates; the approval renderer owns safe wrapping.
    if let Some(command) = super::command_text::full_command_text(input) {
        return command;
    }
    if let Some(summary) = tool_argument_summary(tool_name, input) {
        let path = input
            .get("path")
            .or_else(|| input.get("file"))
            .and_then(Value::as_str);
        if let Some(operation) =
            approval_file_operation(input).filter(|_| path == Some(summary.as_str()))
        {
            return format!("{summary}, {operation}");
        }
        return summary;
    }
    compact_value_preview(input, 80)
}

/// Keep approval-specific distinctions without exposing runtime identifiers.
fn approval_file_operation(input: &Value) -> Option<String> {
    let action = input
        .get("action")
        .or_else(|| input.get("op"))
        .and_then(Value::as_str)?
        .trim();
    let label = match action {
        "" | "exact_patch" => return None,
        "create" if input.get("overwrite").and_then(Value::as_bool) == Some(true) => {
            burin_tui_util::localization::translate("create or replace file").to_string()
        }
        "create" => burin_tui_util::localization::translate("create file").to_string(),
        "delete_range" => burin_tui_util::localization::translate("delete lines").to_string(),
        "replace_range" => burin_tui_util::localization::translate("replace lines").to_string(),
        _ => compact_preview_line(&action.replace('_', " ")),
    };
    (!label.is_empty()).then_some(label)
}

/// Reuse live tool wording for restored calls. Opaque recorded text belongs in
/// expanded detail; it is not a typed producer summary.
pub(in crate::core) fn session_recap_tool_presentation(
    tool: &burin_tui_protocol::HarnSessionRecapToolExchange,
) -> burin_tui_state::session_recap::SessionRecapToolPresentation {
    let name = tool.tool_name.as_deref().unwrap_or("tool");
    let input = tool
        .input
        .as_ref()
        .and_then(|input| tool_argument_summary(name, input));
    let output = tool
        .output
        .as_ref()
        .filter(|output| output.is_object())
        .map(|output| tool_output_summary(name, tool.input.as_ref(), input.as_deref(), output));
    let detail = tool
        .output
        .as_ref()
        .map(|output| redact_secrets_in_text(&full_tool_output_text(output)));
    burin_tui_state::session_recap::SessionRecapToolPresentation {
        input_preview: input,
        purpose: tool.input.as_ref().and_then(tool_purpose),
        output_preview: output,
        output_line_count: tool.output.as_ref().map(tool_output_line_count),
        detail_preview: detail,
        reports_failure: tool
            .output
            .as_ref()
            .is_some_and(tool_result_reports_failure),
    }
}

pub(in crate::core) fn record_tool_input_preview<F>(
    app: &mut App,
    tool_call_id: &str,
    tool_name: &str,
    raw_input: &Value,
    read_file: F,
) where
    F: FnMut(&str) -> Option<String>,
{
    if let Some(summary) = tool_argument_summary(tool_name, raw_input) {
        app.timeline.set_tool_input_preview(tool_call_id, summary);
    }
    if let Some(purpose) = tool_purpose(raw_input) {
        app.timeline.set_tool_purpose(tool_call_id, purpose);
    }
    if let Some(preview) = diff_preview_for_tool_input(tool_name, raw_input, read_file) {
        // The same diff feeds the post-turn review pane (#2218): remember it
        // as a candidate now; the terminal tool status promotes or drops it.
        app.overlay_data
            .review
            .record_candidate(tool_call_id, preview.clone());
        app.timeline
            .set_tool_detail_preview(tool_call_id, preview.unified_diff);
    }
}

fn tool_purpose(input: &Value) -> Option<String> {
    let reason = input.get("reason")?.as_str()?;
    let reason = burin_tui_util::text::strip_ansi(&redact_secrets_in_text(reason));
    let reason = compact_preview_line(&reason);
    (!reason.is_empty()).then(|| truncate_chars(&reason, 200))
}

pub(in crate::core) fn record_permission_preview_on_tool_call(
    app: &mut App,
    fields: &PermissionRequestFields,
    request: &ApprovalRequest,
) {
    app.timeline
        .set_tool_name(&fields.tool_call_id, request.tool_name.clone());
    if let Some(summary) = fields
        .raw_input
        .as_ref()
        .and_then(|raw_input| tool_argument_summary(&request.tool_name, raw_input))
    {
        app.timeline
            .set_tool_input_preview(&fields.tool_call_id, summary);
    }
    if let Some(detail) = request.detail.as_ref() {
        app.timeline
            .set_tool_detail_preview(&fields.tool_call_id, detail.clone());
    }
    if let Some(preview) = request.diff_preview.as_deref() {
        app.overlay_data
            .review
            .record_candidate(&fields.tool_call_id, preview.clone());
    }
}

fn tool_argument_summary(tool_name: &str, input: &Value) -> Option<String> {
    if tool_name == "bundle" {
        let operations = input.get("ops")?.as_array()?;
        let mut counts: Vec<(&str, usize)> = Vec::new();
        for operation in operations {
            let name = operation.get("tool")?.as_str()?;
            if let Some((_, count)) = counts.iter_mut().find(|(seen, _)| *seen == name) {
                *count += 1;
            } else {
                counts.push((name, 1));
            }
        }
        if counts.is_empty() {
            return None;
        }
        return Some(
            counts
                .into_iter()
                .map(|(name, count)| {
                    let label = match (name, count) {
                        ("look", 1) => "Look".to_string(),
                        ("look", _) => "Looks".to_string(),
                        ("search", 1) => "Search".to_string(),
                        ("search", _) => "Searches".to_string(),
                        ("glob", 1) => "Glob".to_string(),
                        ("glob", _) => "Globs".to_string(),
                        _ => {
                            if count == 1 {
                                name.to_string()
                            } else {
                                format!("{name} calls")
                            }
                        }
                    };
                    format!("{count} {label}")
                })
                .collect::<Vec<_>>()
                .join(", "),
        );
    }
    if let Some(command) = super::command_text::command_text(input) {
        return Some(truncate_chars(&command, 4096));
    }

    if tool_name == "search" {
        if let Some(query) = search_query_from_input(input) {
            return Some(query);
        }
    }

    if tool_name == "find_flights" {
        return flight_search_input_summary(input);
    }
    if tool_name == "ask_user" {
        let question = input.get("question").and_then(Value::as_str)?;
        return Some(truncate_chars(question.trim(), 100));
    }
    if matches!(
        tool_name,
        "book_test_flight" | "change_calendar" | "change_email"
    ) {
        return input
            .get("summary")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(|value| truncate_chars(value, 100));
    }

    let path = input
        .get("path")
        .or_else(|| input.get("file"))
        .and_then(Value::as_str);
    if let Some(path) = path {
        return Some(path.to_string());
    }

    input.as_str().map(|s| truncate_chars(s, 100))
}

#[derive(Debug)]
pub(in crate::core) struct ToolOutputPreview {
    pub summary: String,
    pub line_count: usize,
    pub spool: Option<ToolResultSpool>,
    pub spool_error: Option<String>,
    /// The producer's typed envelope says the operation failed, even though the
    /// tool call itself completed. Drives the entry's failure glyph and style.
    pub reports_failure: bool,
}

pub(in crate::core) fn tool_output_preview(
    project_root: &str,
    spool_threshold_bytes: usize,
    tool_call_id: &str,
    tool_name: &str,
    raw_input: Option<&Value>,
    input_preview: Option<&str>,
    output: &Value,
) -> ToolOutputPreview {
    let summary = tool_output_summary(tool_name, raw_input, input_preview, output);
    let reports_failure = tool_result_reports_failure(output);
    let full_output = redact_secrets_in_text(&full_tool_output_text(output));
    let line_count = tool_output_line_count(output);
    if full_output.len() < spool_threshold_bytes {
        return ToolOutputPreview {
            summary,
            line_count,
            spool: None,
            spool_error: None,
            reports_failure,
        };
    }

    match spool_tool_output(project_root, tool_call_id, &full_output) {
        Ok(spool) => {
            // The spool rides on the entry and the expanded view names it once.
            ToolOutputPreview {
                summary,
                line_count,
                spool: Some(spool),
                spool_error: None,
                reports_failure,
            }
        }
        Err(error) => ToolOutputPreview {
            summary,
            line_count,
            spool: None,
            spool_error: Some(format!(
                "Could not save the full output for {tool_call_id}: {error}"
            )),
            reports_failure,
        },
    }
}

pub(in crate::core) fn tool_output_progress_preview(
    tool_name: &str,
    raw_input: Option<&Value>,
    input_preview: Option<&str>,
    output: &Value,
) -> String {
    tool_output_summary(tool_name, raw_input, input_preview, output)
}

/// The Harn tool-handler envelope Burin's first-party producers return: the
/// model-facing observation in `text`, the producer's typed facts in `data`.
/// It is protocol vocabulary and never belongs in the transcript verbatim.
const HANDLER_RESULT_SCHEMA: &str = "harn.agent_tool_handler_result.v2";

struct HandlerEnvelope<'a> {
    text: Option<&'a str>,
    data: Option<&'a Value>,
}

fn handler_envelope(output: &Value) -> Option<HandlerEnvelope<'_>> {
    let obj = output.as_object()?;
    let text = obj.get("text").and_then(Value::as_str);
    let data = obj.get("data").filter(|data| data.is_object());
    let tagged = obj.get("schema").and_then(Value::as_str) == Some(HANDLER_RESULT_SCHEMA);
    // Accept an untagged `{text, data}` pair too: replayed records and older
    // producers carry the same shape without the schema tag.
    if !(tagged || (text.is_some() && data.is_some())) {
        return None;
    }
    Some(HandlerEnvelope { text, data })
}

/// Command statuses that mean the operation did not succeed. A `run` whose
/// command failed still receipts as an OK tool call by design — the tool did
/// its job — so the transcript entry's own success/failure comes from here.
const RUN_FAILURE_STATUSES: [&str; 5] =
    ["failed", "timed_out", "spawn_failed", "blocked", "killed"];

/// Whether a terminal tool result reports a failed operation in its typed
/// envelope. Read the structured field; never the rendered prose.
pub(in crate::core) fn tool_result_reports_failure(output: &Value) -> bool {
    let Some(envelope) = handler_envelope(output) else {
        return false;
    };
    if output.get("ok").and_then(Value::as_bool) == Some(false) {
        return true;
    }
    let Some(data) = envelope.data else {
        return false;
    };
    if data
        .get("dispatch_error")
        .and_then(Value::as_bool)
        .unwrap_or(false)
    {
        return true;
    }
    data.get("command_status")
        .and_then(Value::as_str)
        .is_some_and(|status| RUN_FAILURE_STATUSES.contains(&status.trim()))
}

fn tool_output_summary(
    tool_name: &str,
    raw_input: Option<&Value>,
    input_preview: Option<&str>,
    output: &Value,
) -> String {
    // Search owns its row whatever the wire shape. The first-party producer
    // returns a handler envelope, and the generic envelope path would print
    // the model-facing body verbatim, `search_metadata:` JSON included.
    let envelope = handler_envelope(output);
    if tool_name == "search" {
        let body = output
            .as_str()
            .or_else(|| envelope.as_ref().and_then(|envelope| envelope.text));
        if let Some(body) = body {
            return search_output_summary(raw_input, input_preview, body);
        }
    }
    if let Some(envelope) = envelope {
        return handler_envelope_summary(&envelope, input_preview);
    }
    if tool_name == "bundle" {
        if let Some(summary) = output_text(output)
            .as_deref()
            .and_then(bundle_output_summary)
        {
            return summary;
        }
    }
    for key in ["human_summary", "display_summary", "summary"] {
        if let Some(text) = output.get(key).and_then(Value::as_str) {
            return compact_truncated_text(text);
        }
    }
    if let Some(summary) = humanize_structured_tool_error(output) {
        return truncate_chars(&summary, 160);
    }
    if tool_name == "search" {
        if let Some(text) = output_text(output) {
            return search_output_summary(raw_input, input_preview, &text);
        }
    }
    if tool_name == "find_flights" {
        if let Some(summary) = flight_search_output_summary(output) {
            return summary;
        }
    }
    if let Some(text) = output.as_str() {
        if tool_name == "ask_user" && text == crate::core::question::NO_ANSWER {
            return burin_tui_util::localization::translate("No answer").to_string();
        }
        return compact_truncated_text(text);
    }
    for key in [
        "message", "stdout", "stderr", "output", "result", "reason", "error",
    ] {
        if let Some(text) = output.get(key).and_then(Value::as_str) {
            return compact_truncated_text(text);
        }
    }
    // Nested `{ result: { reason, ... } }` / `{ denial: { reason, ... } }` shapes
    // from Harn approval denials — never dump the whole dict into the compact row.
    for nest in ["result", "denial"] {
        if let Some(nested) = output.get(nest) {
            if let Some(summary) = humanize_structured_tool_error(nested) {
                return truncate_chars(&summary, 160);
            }
            for key in ["reason", "message", "error", "next_step"] {
                if let Some(text) = nested.get(key).and_then(Value::as_str) {
                    return compact_truncated_text(text);
                }
            }
        }
    }
    compact_truncated_text(&full_tool_output_text(output))
}

/// Render a Harn handler envelope as product output: typed producer facts
/// first, then the model-facing body — never the envelope itself.
fn handler_envelope_summary(envelope: &HandlerEnvelope<'_>, input_preview: Option<&str>) -> String {
    if let Some(data) = envelope.data {
        if let Some(summary) = run_result_summary(data, envelope.text, input_preview) {
            return summary;
        }
        if let Some(summary) = edit_result_summary(data) {
            return summary;
        }
        for key in ["human_summary", "display_summary", "summary"] {
            if let Some(text) = data.get(key).and_then(Value::as_str) {
                return compact_truncated_text(text);
            }
        }
        if let Some(summary) = humanize_structured_tool_error(data) {
            return truncate_chars(&summary, 160);
        }
    }
    match envelope.text.map(str::trim).filter(|text| !text.is_empty()) {
        Some(text) => compact_truncated_text(text),
        None => "no output".to_string(),
    }
}

/// Plain-English status word for a typed `RunCommandStatus`. The producer
/// renders its own header into `text`; this is the transcript's own wording so
/// a reworded body cannot change what the entry says happened.
fn run_status_phrase(status: &str) -> &'static str {
    match status {
        "succeeded" => "Command succeeded",
        "failed" => "Command failed",
        "timed_out" => "Command timed out",
        "spawn_failed" => "Command failed to start",
        "blocked" => "Command blocked",
        "killed" => "Command was killed",
        "running" => "Command running in background",
        _ => "Command finished",
    }
}

/// Tail lines of a command's own output kept in the compact transcript row.
const RUN_PREVIEW_TAIL_LINES: usize = 6;

fn run_result_summary(
    data: &Value,
    text: Option<&str>,
    input_preview: Option<&str>,
) -> Option<String> {
    let status = data
        .get("command_status")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|status| !status.is_empty() && *status != "unknown")?;
    let outcome = data.get("run_outcome");
    // A command still running has no exit code; the producer's `-1` is a
    // placeholder, not a result.
    let exit = outcome
        .and_then(|outcome| outcome.get("exit_code"))
        .and_then(Value::as_i64)
        .filter(|_| status != "running");
    let mut header = match (status, exit) {
        ("succeeded" | "failed", Some(exit)) => format!("Exit {exit}"),
        (_, Some(exit)) => format!("{} (exit {exit})", run_status_phrase(status)),
        (_, None) => run_status_phrase(status).to_string(),
    };
    // The entry header already carries the input preview, so only name the
    // command here when that row does not already show it.
    if let Some(command) = outcome
        .and_then(|outcome| outcome.get("command"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|command| !command.is_empty())
        .filter(|command| !input_preview.is_some_and(|shown| shown.contains(*command)))
    {
        header.push_str(&format!(", {}", truncate_chars(command, 80)));
    }

    let mut parts = vec![header];
    let (body, artifact) = text.map(run_output_body).unwrap_or_default();
    let tail = body.len().saturating_sub(RUN_PREVIEW_TAIL_LINES);
    parts.extend(body.into_iter().skip(tail));
    if let Some(artifact) = artifact {
        parts.push(format!("Full output: {artifact}"));
    }
    let joined = redact_secrets_in_text(&parts.join("\n"));
    Some(compact_preview_lines(
        &joined,
        RUN_PREVIEW_TAIL_LINES + 2,
        TOOL_RESULT_PREVIEW_LINE_CHARS,
    ))
}

/// Split a rendered command body into its own output lines and the pointer to
/// the saved full output. The producer's `Command <word> (exit N)` header is
/// dropped because the summary states that from the typed fields instead.
fn run_output_body(text: &str) -> (Vec<String>, Option<String>) {
    let mut artifact = None;
    let mut lines: Vec<String> = Vec::new();
    let mut header_seen = false;
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if !header_seen {
            header_seen = true;
            if trimmed.starts_with("Command ") {
                continue;
            }
        }
        if let Some(path) = trimmed
            .strip_prefix("Full output: ")
            .or_else(|| trimmed.strip_prefix("Output artifact: "))
        {
            artifact = Some(path.trim().to_string());
            continue;
        }
        lines.push(line.to_string());
    }
    (lines, artifact)
}

fn edit_result_summary(data: &Value) -> Option<String> {
    let changed = data.get("changed_paths").and_then(Value::as_array);
    let mutation = data
        .get("mutation_status")
        .and_then(Value::as_str)
        .map(str::trim);
    if changed.is_none() && mutation.is_none() {
        return None;
    }
    let paths: Vec<&str> = changed
        .map(|paths| paths.iter().filter_map(changed_path_text).collect())
        .unwrap_or_default();
    let mut summary = match paths.len() {
        0 if mutation == Some("applied") => "File changed".to_string(),
        0 => "No files changed".to_string(),
        1 => format!("1 file changed, {}", truncate_chars(paths[0], 80)),
        count => format!("{count} files changed"),
    };
    let errors = data
        .get("diagnostics_error_count")
        .and_then(Value::as_i64)
        .unwrap_or(0);
    if errors > 0 {
        let noun = if errors == 1 { "error" } else { "errors" };
        summary.push_str(&format!(", {errors} {noun}"));
    }
    Some(summary)
}

/// A changed-path entry is either a bare path or a record carrying one.
fn changed_path_text(entry: &Value) -> Option<&str> {
    entry
        .as_str()
        .or_else(|| entry.get("file_path").and_then(Value::as_str))
        .or_else(|| entry.get("path").and_then(Value::as_str))
        .map(str::trim)
        .filter(|path| !path.is_empty())
}

/// Sections listed by name in a `bundle` summary before the rest are counted.
const BUNDLE_PREVIEW_SECTIONS: usize = 4;

/// Name the sections a `bundle` returned and how much each carries, instead of
/// pasting whichever interior file lines happened to land first.
fn bundle_output_summary(text: &str) -> Option<String> {
    let mut sections: Vec<(String, usize)> = Vec::new();
    for line in text.lines() {
        match bundle_section_name(line) {
            Some(name) => sections.push((name, 0)),
            None if line.trim().is_empty() => {}
            None => {
                if let Some((_, lines)) = sections.last_mut() {
                    *lines += 1;
                }
            }
        }
    }
    if sections.is_empty() {
        return None;
    }
    let total = sections.len();
    let listed: Vec<String> = sections
        .iter()
        .take(BUNDLE_PREVIEW_SECTIONS)
        .map(|(name, lines)| {
            let noun = if *lines == 1 { "line" } else { "lines" };
            format!("{} ({lines} {noun})", truncate_chars(name, 40))
        })
        .collect();
    // No `bundle` prefix: the entry label already names the tool, and repeating
    // it renders the name twice without describing what was read.
    let noun = if total == 1 { "section" } else { "sections" };
    let mut summary = format!("{total} {noun}, {}", listed.join(", "));
    if total > listed.len() {
        summary.push_str(&format!(", +{} more", total - listed.len()));
    }
    Some(truncate_chars(&summary, 200))
}

/// The `── name ──` marker `format_bundle_result` writes around each child
/// call's output. Accepts any horizontal rule character so a rendered variant
/// of the same marker still reads as a section; two rule characters are
/// required on each side so a bulleted body line cannot pass as one.
fn bundle_section_name(line: &str) -> Option<String> {
    let trimmed = line.trim();
    let rule = |c: char| matches!(c, '─' | '—' | '–' | '-');
    let leading = trimmed.chars().take_while(|c| rule(*c)).count();
    let trailing = trimmed.chars().rev().take_while(|c| rule(*c)).count();
    if leading < 2 || trailing < 2 {
        return None;
    }
    let name = trimmed.trim_matches(|c| rule(c) || c == ' ').trim();
    (!name.is_empty()).then(|| name.to_string())
}

fn flight_search_input_summary(input: &Value) -> Option<String> {
    let action = input
        .get("action")
        .and_then(Value::as_str)
        .unwrap_or("search");
    if action != "search" {
        return Some(action.replace('_', " "));
    }
    let slices = input.get("slices").and_then(Value::as_array)?;
    let legs: Vec<String> = slices
        .iter()
        .filter_map(|slice| {
            let origin = slice.get("origin").and_then(Value::as_str)?;
            let destination = slice.get("destination").and_then(Value::as_str)?;
            let date = slice.get("departure_date").and_then(Value::as_str);
            Some(match date {
                Some(date) => format!("{origin} → {destination} on {date}"),
                None => format!("{origin} → {destination}"),
            })
        })
        .collect();
    (!legs.is_empty()).then(|| burin_tui_util::metadata_line::join_metadata(&legs))
}

fn flight_search_output_summary(output: &Value) -> Option<String> {
    let offers = output
        .get("data")
        .and_then(|data| data.get("offers"))
        .and_then(Value::as_array)?;
    if offers.is_empty() {
        return Some("No flight offers found.".to_string());
    }
    let cheapest = offers
        .iter()
        .filter_map(|offer| {
            let amount = offer.get("total_amount")?.as_str()?.parse::<f64>().ok()?;
            let currency = offer.get("total_currency")?.as_str()?;
            amount.is_finite().then_some((amount, currency))
        })
        .min_by(|left, right| left.0.total_cmp(&right.0));
    let noun = if offers.len() == 1 { "offer" } else { "offers" };
    match cheapest {
        Some((amount, currency)) => Some(format!(
            "{} flight {noun}, from {amount:.2} {currency}",
            offers.len()
        )),
        None => Some(format!("{} flight {noun}", offers.len())),
    }
}

/// Max real lines kept in a compact tool-result preview (burin#5349).
const TOOL_RESULT_PREVIEW_LINES: usize = 4;
/// Per-line char budget for a compact tool-result preview line.
const TOOL_RESULT_PREVIEW_LINE_CHARS: usize = 160;

fn compact_truncated_text(text: &str) -> String {
    let redacted = redact_secrets_in_text(text);
    // Preserve the first N source lines so numbered look/read output stays
    // readable in the transcript. Do not collapse through `compact_preview_line`
    // here — that strips newlines and glues gutters onto code.
    compact_preview_lines(
        &redacted,
        TOOL_RESULT_PREVIEW_LINES,
        TOOL_RESULT_PREVIEW_LINE_CHARS,
    )
}

/// Prefer a plain-English one-liner over dumping structured permission/denial
/// JSON into the transcript compact row.
fn humanize_structured_tool_error(output: &Value) -> Option<String> {
    let obj = output.as_object()?;
    let reason = obj
        .get("reason")
        .and_then(Value::as_str)
        .or_else(|| {
            obj.get("denial")
                .and_then(|d| d.get("reason"))
                .and_then(Value::as_str)
        })
        .map(str::trim)
        .filter(|s| !s.is_empty())?;
    let error = obj.get("error").and_then(Value::as_str).unwrap_or("");
    let gate = obj
        .get("denial")
        .and_then(|d| d.get("gate"))
        .and_then(Value::as_str)
        .or_else(|| obj.get("gate").and_then(Value::as_str))
        .unwrap_or("");
    let summary = if error == "permission_denied"
        || gate.contains("approval")
        || reason.contains("approval")
        || reason.contains("permission")
    {
        format!("Permission denied: {reason}")
    } else if !error.is_empty() && error != reason {
        format!("{error}: {reason}")
    } else {
        reason.to_string()
    };
    Some(compact_preview_line(&summary))
}

/// Prefix of the producer's typed metadata line
/// (`pipelines/lib/types/search.harn::SEARCH_METADATA_PREFIX`). The line is a
/// model-facing forensic record; the row reads its fields and never prints it.
const SEARCH_METADATA_PREFIX: &str = "search_metadata:";

/// The producer's `search_metadata:` record, if the result carries one.
fn search_metadata(text: &str) -> Option<Value> {
    text.lines().find_map(|line| {
        let raw = line.trim().strip_prefix(SEARCH_METADATA_PREFIX)?;
        serde_json::from_str::<Value>(raw.trim())
            .ok()
            .filter(Value::is_object)
    })
}

/// Say in words how a query was actually matched when it was not matched the
/// way it was written. Reads the typed `literal_fallback` / `fallback_reason`
/// fields, never the rendered prose.
fn search_fallback_phrase(metadata: &Value) -> Option<&'static str> {
    if metadata.get("literal_fallback").and_then(Value::as_bool) != Some(true)
        || metadata.get("effective_mode").and_then(Value::as_str) != Some("literal")
    {
        return None;
    }
    match metadata.get("fallback_reason").and_then(Value::as_str)? {
        "invalid_regex" => Some("not a valid regex, searched as plain text"),
        "regex_zero_match" => Some("no regex matches, searched as plain text"),
        _ => None,
    }
}

fn search_output_summary(
    raw_input: Option<&Value>,
    input_preview: Option<&str>,
    text: &str,
) -> String {
    let query = raw_input.and_then(search_query_from_input).or_else(|| {
        input_preview
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(str::to_string)
    });
    let scope = raw_input.and_then(search_scope_from_input);
    let metadata = search_metadata(text);
    let trimmed = text.trim();
    let status = if let Some(error) = trimmed.strip_prefix("Error:") {
        let reason = error.lines().next().unwrap_or_default().trim();
        if reason.is_empty() {
            "error".to_string()
        } else {
            redact_secrets_in_text(&truncate_chars(reason, 96))
        }
    } else if trimmed.starts_with("No matches found") {
        "no matches".to_string()
    } else {
        let matches = search_match_line_count(trimmed);
        if matches == 1 {
            "1 match".to_string()
        } else {
            format!("{matches} matches")
        }
    };
    let mut summary = match query {
        Some(query) => format!("search \"{}\", {}", truncate_chars(&query, 48), status),
        None => format!("search, {status}"),
    };
    if let Some(scope) = scope {
        summary.push_str(&format!(", {scope}"));
    }
    if let Some(phrase) = metadata.as_ref().and_then(search_fallback_phrase) {
        summary.push_str(&format!(", {phrase}"));
    }
    if trimmed.contains("... truncated") || trimmed.contains("Search results were truncated") {
        summary.push_str(", truncated");
    }
    summary
}

fn search_query_from_input(input: &Value) -> Option<String> {
    ["query", "pattern", "word"].iter().find_map(|key| {
        input
            .get(*key)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(ToString::to_string)
    })
}

fn search_scope_from_input(input: &Value) -> Option<String> {
    if let Some(path) = input
        .get("path")
        .or_else(|| input.get("folder"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty() && *value != ".")
    {
        return Some(format!("in {path}"));
    }
    input
        .get("file_glob")
        .or_else(|| input.get("glob"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(|glob| format!("glob {glob}"))
}

fn output_text(output: &Value) -> Option<String> {
    if let Some(text) = output.as_str() {
        return Some(text.to_string());
    }
    for key in ["text", "output", "result", "stdout", "stderr", "message"] {
        if let Some(text) = output.get(key).and_then(Value::as_str) {
            return Some(text.to_string());
        }
    }
    None
}

fn tool_output_line_count(output: &Value) -> usize {
    let text = output_text(output).unwrap_or_else(|| full_tool_output_text(output));
    burin_tui_render::tool_call::tool_output_line_count(&text)
}

fn search_match_line_count(text: &str) -> usize {
    text.lines()
        .map(str::trim)
        .filter(|line| {
            !line.is_empty()
                && !line.starts_with("Text matches for ")
                && !line.starts_with("Path matches for ")
                && !line.starts_with("Search results were truncated")
                && !line.starts_with("Next steps:")
                && !line.starts_with(SEARCH_METADATA_PREFIX)
                && *line != "... truncated"
        })
        .count()
}

fn full_tool_output_text(output: &Value) -> String {
    output.as_str().map(ToString::to_string).unwrap_or_else(|| {
        serde_json::to_string_pretty(output).unwrap_or_else(|_| output.to_string())
    })
}

fn spool_tool_output(
    project_root: &str,
    tool_call_id: &str,
    output: &str,
) -> std::io::Result<ToolResultSpool> {
    let dir = burin_tui_util::burin_dir::ensure_project_burin_subdir(project_root, "tool-results")?;
    let stem = safe_spool_stem(tool_call_id);
    for suffix in 0..1000 {
        let filename = if suffix == 0 {
            format!("{stem}.txt")
        } else {
            format!("{stem}-{suffix}.txt")
        };
        let path = dir.join(&filename);
        let mut file = match OpenOptions::new().write(true).create_new(true).open(&path) {
            Ok(file) => file,
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(error) => return Err(error),
        };
        file.write_all(output.as_bytes())?;
        return Ok(ToolResultSpool {
            path: format!(".burin/tool-results/{filename}"),
            byte_len: output.len(),
            line_count: line_count(output),
        });
    }
    Err(std::io::Error::new(
        std::io::ErrorKind::AlreadyExists,
        "could not choose a unique tool-result filename",
    ))
}

fn safe_spool_stem(tool_call_id: &str) -> String {
    let stem: String = tool_call_id
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '-' | '_') {
                c
            } else {
                '_'
            }
        })
        .take(80)
        .collect();
    if stem.is_empty() {
        "tool-result".to_string()
    } else {
        stem
    }
}

fn line_count(output: &str) -> usize {
    if output.is_empty() {
        0
    } else {
        output.split('\n').count()
    }
}

fn compact_value_preview(value: &Value, max_chars: usize) -> String {
    truncate_chars(&value.to_string(), max_chars)
}

fn truncate_chars(value: &str, max_chars: usize) -> String {
    if value.chars().count() > max_chars {
        let head: String = value.chars().take(max_chars.saturating_sub(1)).collect();
        format!("{head}…")
    } else {
        value.to_string()
    }
}

#[cfg(test)]
mod assistant_tool_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn bundle_summary_counts_repeated_operations_from_structured_input() {
        let input = json!({"ops": [
            {"tool": "look", "args": {"file": "Look, Look"}},
            {"tool": "look", "args": {"file": "two"}},
            {"tool": "look", "args": {"file": "three"}},
            {"tool": "glob", "args": {"pattern": "*.rs"}}
        ]});
        assert_eq!(
            tool_argument_summary("bundle", &input).as_deref(),
            Some("3 Looks, 1 Glob")
        );
    }

    #[test]
    fn a_question_row_shows_the_question_and_what_the_person_did() {
        let input = json!({"question": "Which folder?", "options": ["src", "docs"]});
        assert_eq!(
            tool_argument_summary("ask_user", &input).as_deref(),
            Some("Which folder?")
        );
        for (answer, shown) in [
            ("docs", "docs"),
            (crate::core::question::NO_ANSWER, "No answer"),
        ] {
            assert_eq!(
                tool_output_summary("ask_user", Some(&input), None, &json!(answer)),
                shown
            );
        }
    }

    #[test]
    fn saved_tool_recap_preserves_the_stated_reason() {
        let tool: burin_tui_protocol::HarnSessionRecapToolExchange =
            serde_json::from_value(json!({
                "toolCallId": "run-1", "toolName": "run", "state": "completed",
                "callObserved": true, "resultObserved": true,
                "input": {"command": "git status", "reason": "Check the project."},
                "output": {"outcome": "ok"}, "sourceEventIds": [1, 2]
            }))
            .unwrap();
        let restored = session_recap_tool_presentation(&tool);
        assert_eq!(restored.input_preview.as_deref(), Some("git status"));
        assert_eq!(restored.purpose.as_deref(), Some("Check the project."));
    }

    #[test]
    fn flight_search_input_is_a_plain_route_not_raw_json() {
        let input = json!({
            "action": "search",
            "slices": [
                {"origin": "SFO", "destination": "YYZ", "departure_date": "2026-09-04"},
                {"origin": "YYZ", "destination": "SFO", "departure_date": "2026-09-08"}
            ]
        });
        assert_eq!(
            tool_argument_summary("find_flights", &input).as_deref(),
            Some("SFO → YYZ on 2026-09-04, YYZ → SFO on 2026-09-08")
        );
    }

    #[test]
    fn flight_search_output_shows_offer_count_and_lowest_price() {
        let output = json!({"data": {"offers": [
            {"total_amount": "291.57", "total_currency": "USD"},
            {"total_amount": "286.51", "total_currency": "USD"}
        ]}});
        assert_eq!(
            flight_search_output_summary(&output).as_deref(),
            Some("2 flight offers, from 286.51 USD")
        );
    }

    /// The live `run` envelope: `raw_output` is the producer's
    /// `harn.agent_tool_handler_result.v2` verbatim, so the typed command facts
    /// sit under `data` and the model-facing body under `text`.
    fn run_envelope(command_status: &str, exit_code: i64, command: &str, text: &str) -> Value {
        json!({
            "schema": "harn.agent_tool_handler_result.v2",
            "outcome": "ok",
            "text": text,
            "data": {
                "command_status": command_status,
                "denial": Value::Null,
                "dispatch_error": false,
                "run_outcome": {
                    "schema": "burin.tool_run_outcome.v1",
                    "command_status": command_status,
                    "exit_code": exit_code,
                    "command": command,
                    "intent": "",
                },
                "test_outcome": Value::Null,
            }
        })
    }

    #[test]
    fn failed_run_summary_is_product_output_not_the_wire_envelope() {
        let output = run_envelope(
            "failed",
            2,
            "make check",
            "Command failed (exit 2): make check\nerror[E0425]: cannot find value `foo`\n --> src/lib.rs:12:5\nerror: could not compile `burin-tui`\n\nFull output: .burin/run-output/17.txt",
        );
        let summary = tool_output_summary("run", None, None, &output);
        assert!(
            !summary.contains("command_status") && !summary.contains("\"data\""),
            "transcript must never print the protocol envelope: {summary}"
        );
        assert!(
            summary.starts_with("Exit 2"),
            "failure and exit code lead the summary: {summary}"
        );
        assert!(
            summary.contains("error: could not compile `burin-tui`"),
            "the command's own output is the snippet: {summary}"
        );
        assert!(
            summary.contains(".burin/run-output/17.txt"),
            "the saved-output pointer survives: {summary}"
        );
    }

    #[test]
    fn failed_run_envelope_reports_failure_for_the_entry_glyph() {
        assert!(tool_result_reports_failure(&run_envelope(
            "failed",
            1,
            "pytest -q",
            "Command failed (exit 1)"
        )));
        assert!(!tool_result_reports_failure(&run_envelope(
            "succeeded",
            0,
            "pytest -q",
            "Command succeeded (exit 0)"
        )));
    }

    /// Every abnormal command status reaches the entry as a failure, so the
    /// transcript projection keeps that row out of a folded activity group.
    #[test]
    fn every_abnormal_command_status_reports_failure() {
        for status in ["failed", "timed_out", "killed", "blocked", "spawn_failed"] {
            assert!(
                tool_result_reports_failure(&run_envelope(status, 1, "cargo test", "x")),
                "{status} must report failure"
            );
        }
    }

    #[test]
    fn blocked_run_envelope_reports_failure() {
        assert!(tool_result_reports_failure(&run_envelope(
            "blocked",
            -1,
            "rm -rf /",
            "Error: command blocked"
        )));
    }

    #[test]
    fn edit_summary_is_a_plain_file_count_not_the_wire_envelope() {
        let output = json!({
            "schema": "harn.agent_tool_handler_result.v2",
            "outcome": "ok",
            "text": "Edited src/lib.rs",
            "data": {
                "mutation_status": "applied",
                "changed_paths": ["src/lib.rs"],
                "diagnostics_error_count": 0,
                "edit_outcome": {"schema": "burin.tool_edit_outcome.v1"},
            }
        });
        let summary = tool_output_summary("edit", None, None, &output);
        assert!(
            !summary.contains("changed_paths") && !summary.contains("\"data\""),
            "transcript must never print the protocol envelope: {summary}"
        );
        assert_eq!(summary, "1 file changed, src/lib.rs");
    }

    #[test]
    fn bundle_summary_names_sections_instead_of_interior_source_lines() {
        let output = json!(
            "── guidance ──\n280\tfn resolve(&self) -> Result<()> {\n281\t    self.inner.take()\n282\t}\n\n── rust_files ──\ncrates/a.rs\ncrates/b.rs\ncrates/c.rs"
        );
        let summary = tool_output_summary("bundle", None, None, &output);
        assert!(
            !summary.contains("fn resolve"),
            "interior body lines are elided: {summary}"
        );
        assert!(
            summary.contains("guidance") && summary.contains("rust_files"),
            "section names carry the signal: {summary}"
        );
        assert!(
            summary.contains('3'),
            "each section reports its line count: {summary}"
        );
    }

    /// Negative control for the section-marker reader: body lines that merely
    /// start and end with a dash are content, not section headers.
    #[test]
    fn bundle_section_marker_does_not_match_a_dashed_body_line() {
        assert_eq!(
            bundle_section_name("── guidance ──").as_deref(),
            Some("guidance")
        );
        assert_eq!(bundle_section_name("- a bulleted line -"), None);
        assert_eq!(bundle_section_name("--- a/src/lib.rs"), None);
        assert_eq!(bundle_section_name("────────"), None);
    }
}
