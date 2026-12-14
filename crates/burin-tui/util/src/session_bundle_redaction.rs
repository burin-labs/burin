//! One owner for session-bundle preview vs sanitized export.
//!
//! Harn's sanitizer (`harn session export`) is the only redaction policy.
//! This module classifies the input so a session bundle is never fed to that
//! command as if it were a run record — the defect that blanked `source.task`,
//! `status`, `run_record_id`, `tools.calls`, and `transcript.messages` without
//! ledgering them.

use anyhow::{anyhow, Result};
use serde_json::Value;
use std::path::Path;

pub const SESSION_BUNDLE_TYPE: &str = "harn_session_bundle";
pub const RUN_RECORD_TYPE: &str = "run_record";
pub const HARN_RUN_TYPE: &str = "run";

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SessionDocumentKind {
    RunRecord,
    SessionBundle { mode: String },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PreviewPlan {
    /// Already a sanitized or replay-only bundle: return it unchanged.
    Identity,
    /// Run Harn's sanitizer over this run-record document (file or extracted).
    Sanitize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerGap {
    pub path: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RedactionEntryRef {
    pub path: String,
    pub class: String,
    pub action: String,
}

pub fn read_session_document(path: &Path) -> Result<Value> {
    let content = std::fs::read_to_string(path).map_err(|error| {
        anyhow!(
            "session document {} is missing or unreadable: {error}",
            path.display()
        )
    })?;
    parse_session_document(&content)
}

pub fn parse_session_document(content: &str) -> Result<Value> {
    let trimmed = content.trim();
    if trimmed.is_empty() {
        return Err(anyhow!("session document is empty"));
    }
    serde_json::from_str(trimmed).map_err(|_| anyhow!("session document is not valid JSON"))
}

pub fn classify_session_document(value: &Value) -> Result<SessionDocumentKind> {
    match value.get("_type").and_then(Value::as_str) {
        Some(SESSION_BUNDLE_TYPE) => {
            let mode = value
                .pointer("/redaction/mode")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_string();
            if mode.is_empty() {
                return Err(anyhow!(
                    "session bundle is missing redaction.mode; expected sanitized, local, or replay_only"
                ));
            }
            Ok(SessionDocumentKind::SessionBundle { mode })
        }
        Some(RUN_RECORD_TYPE) | Some(HARN_RUN_TYPE) | None => Ok(SessionDocumentKind::RunRecord),
        Some(other) => Err(anyhow!(
            "unsupported session document type \"{other}\"; expected {HARN_RUN_TYPE}, {RUN_RECORD_TYPE}, or {SESSION_BUNDLE_TYPE}"
        )),
    }
}

pub fn plan_redaction_preview(value: &Value) -> Result<PreviewPlan> {
    match classify_session_document(value)? {
        SessionDocumentKind::RunRecord => Ok(PreviewPlan::Sanitize),
        SessionDocumentKind::SessionBundle { mode }
            if mode == "sanitized" || mode == "replay_only" || mode == "replay-only" =>
        {
            Ok(PreviewPlan::Identity)
        }
        SessionDocumentKind::SessionBundle { mode } if mode == "local" => Ok(PreviewPlan::Sanitize),
        SessionDocumentKind::SessionBundle { mode } => Err(anyhow!(
            "unsupported session bundle redaction mode \"{mode}\"; expected sanitized, local, or replay_only"
        )),
    }
}

pub fn deny_export_of_session_bundle(kind: &SessionDocumentKind) -> Result<()> {
    if matches!(kind, SessionDocumentKind::SessionBundle { .. }) {
        return Err(anyhow!(
            "sessions export requires a run-record, not a session bundle; use redaction-preview to inspect a bundle"
        ));
    }
    Ok(())
}

pub fn embedded_run_record(bundle: &Value) -> Result<&Value> {
    bundle.pointer("/replay/run_record").ok_or_else(|| {
        anyhow!("session bundle is missing replay.run_record; cannot dry-run the sanitizer")
    })
}

pub fn redaction_entries(value: &Value) -> Vec<RedactionEntryRef> {
    value
        .pointer("/redaction/entries")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|entry| {
            Some(RedactionEntryRef {
                path: entry.get("path")?.as_str()?.to_string(),
                class: entry.get("class")?.as_str()?.to_string(),
                action: entry.get("action")?.as_str()?.to_string(),
            })
        })
        .collect()
}

pub fn malformed_redaction_entries(value: &Value) -> Vec<String> {
    value
        .pointer("/redaction/entries")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .enumerate()
        .filter_map(|(index, entry)| {
            let path = entry.get("path").and_then(Value::as_str).unwrap_or("");
            let class = entry.get("class").and_then(Value::as_str).unwrap_or("");
            let action = entry.get("action").and_then(Value::as_str).unwrap_or("");
            if path.is_empty() || class.is_empty() || action.is_empty() {
                Some(format!("$.redaction.entries[{index}]"))
            } else {
                None
            }
        })
        .collect()
}

/// Paths whose content was blanked or replaced without a matching ledger entry.
pub fn unledgered_content_blanks(before: &Value, after: &Value) -> Vec<LedgerGap> {
    let ledger: std::collections::BTreeSet<String> = redaction_entries(after)
        .into_iter()
        .map(|entry| entry.path)
        .collect();
    let mut gaps = Vec::new();
    collect_unledgered_blanks(before, after, "$", &ledger, &mut gaps);
    gaps
}

fn collect_unledgered_blanks(
    before: &Value,
    after: &Value,
    path: &str,
    ledger: &std::collections::BTreeSet<String>,
    gaps: &mut Vec<LedgerGap>,
) {
    if path.starts_with("$.redaction") {
        return;
    }
    if is_content_blank(before, after) {
        if !ledger.contains(path) {
            gaps.push(LedgerGap {
                path: path.to_string(),
            });
        }
        return;
    }
    match (before, after) {
        (Value::Object(before_map), Value::Object(after_map)) => {
            let mut keys: Vec<&String> = before_map.keys().collect();
            keys.sort();
            for key in keys {
                let child = json_path_child(path, key);
                match (before_map.get(key), after_map.get(key)) {
                    (Some(before_child), Some(after_child)) => {
                        collect_unledgered_blanks(before_child, after_child, &child, ledger, gaps);
                    }
                    (Some(before_child), None)
                        if !is_already_blank(before_child) && !ledger.contains(&child) =>
                    {
                        gaps.push(LedgerGap { path: child });
                    }
                    _ => {}
                }
            }
        }
        (Value::Array(before_items), Value::Array(after_items)) => {
            for (index, before_item) in before_items.iter().enumerate() {
                let child = format!("{path}[{index}]");
                match after_items.get(index) {
                    Some(after_item) => {
                        collect_unledgered_blanks(before_item, after_item, &child, ledger, gaps);
                    }
                    None if !is_already_blank(before_item) && !ledger.contains(&child) => {
                        gaps.push(LedgerGap { path: child });
                    }
                    _ => {}
                }
            }
        }
        _ => {}
    }
}

fn is_content_blank(before: &Value, after: &Value) -> bool {
    if before == after {
        return false;
    }
    match after {
        Value::String(text)
            if text.is_empty()
                || text == "[redacted]"
                || text == "[REDACTED]"
                || text == "[withheld]" =>
        {
            !is_already_blank(before)
        }
        Value::Array(items) if items.is_empty() => match before {
            Value::Array(before_items) => !before_items.is_empty(),
            _ => !before.is_null(),
        },
        _ => false,
    }
}

fn is_already_blank(value: &Value) -> bool {
    match value {
        Value::Null => true,
        Value::String(text) => {
            text.is_empty() || text == "[redacted]" || text == "[REDACTED]" || text == "[withheld]"
        }
        Value::Array(items) => items.is_empty(),
        _ => false,
    }
}

fn json_path_child(path: &str, key: &str) -> String {
    if key
        .chars()
        .all(|ch| ch.is_ascii_alphanumeric() || ch == '_')
    {
        format!("{path}.{key}")
    } else {
        format!("{path}[{key:?}]")
    }
}

/// The Harn footgun #6482 reproduces: feeding a bundle to `session export`
/// serde-decodes it as a run record, so bundle-owned fields disappear.
pub fn misread_bundle_as_run_record(bundle: &Value) -> Value {
    serde_json::json!({
        "_type": RUN_RECORD_TYPE,
        "id": bundle.get("id").and_then(Value::as_str).unwrap_or(""),
        "task": bundle.get("task").and_then(Value::as_str).unwrap_or(""),
        "status": bundle.get("status").and_then(Value::as_str).unwrap_or(""),
        "tool_recordings": [],
        "transcript": {"messages": []},
        "source": {
            "task": "",
            "status": "",
            "run_record_id": ""
        },
        "tools": {"calls": []},
        "redaction": bundle.get("redaction").cloned().unwrap_or(Value::Null),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn sanitized_bundle() -> Value {
        json!({
            "_type": SESSION_BUNDLE_TYPE,
            "schema_version": 1,
            "source": {
                "kind": "run_record",
                "run_record_id": "10844253-b41f-4c2a-9d11-aaaaaaaaaaaa",
                "workflow_id": "wf",
                "task": "Goal: ship a small feature end-to-end",
                "status": "completed",
                "persisted_path": "[redacted]"
            },
            "transcript": {
                "sections": [{
                    "id": "run",
                    "messages": [
                        {"role": "user", "content": "ship it"},
                        {"role": "assistant", "content": "done"}
                    ]
                }]
            },
            "tools": {
                "schemas": [],
                "calls": [
                    {"tool_name": "read_file"},
                    {"tool_name": "edit"}
                ]
            },
            "replay": {
                "run_record": {
                    "_type": RUN_RECORD_TYPE,
                    "id": "10844253-b41f-4c2a-9d11-aaaaaaaaaaaa",
                    "task": "Goal: ship a small feature end-to-end",
                    "status": "completed"
                }
            },
            "redaction": {
                "mode": "sanitized",
                "policy": "harn_vm::redact::RedactionPolicy::default+session_bundle_local_paths",
                "placeholder": "[redacted]",
                "unsafe_secret_markers_rejected": true,
                "entries": [{
                    "path": "$.source.persisted_path",
                    "class": "sensitive_field",
                    "action": "replaced",
                    "replacement": "[redacted]"
                }]
            }
        })
    }

    #[test]
    fn misreading_a_bundle_as_a_run_record_blanks_unledgered_fields() {
        let bundle = sanitized_bundle();
        let misread = misread_bundle_as_run_record(&bundle);
        let projected = json!({
            "source": {
                "task": misread["source"]["task"].clone(),
                "status": misread["source"]["status"].clone(),
                "run_record_id": misread["source"]["run_record_id"].clone(),
                "persisted_path": bundle["source"]["persisted_path"].clone()
            },
            "tools": {"calls": misread["tools"]["calls"].clone()},
            "transcript": {
                "sections": [{"messages": misread["transcript"]["messages"].clone()}]
            },
            "redaction": bundle["redaction"].clone()
        });
        let gaps = unledgered_content_blanks(&bundle, &projected);
        let paths: Vec<&str> = gaps.iter().map(|gap| gap.path.as_str()).collect();
        assert!(
            paths.iter().any(|path| path.contains("task")),
            "negative control must blank source.task without a ledger entry: {paths:?}"
        );
        assert!(
            paths.iter().any(|path| path.contains("status")),
            "negative control must blank status without a ledger entry: {paths:?}"
        );
        assert!(
            paths.iter().any(|path| path.contains("run_record_id")),
            "negative control must blank run_record_id without a ledger entry: {paths:?}"
        );
        assert!(
            paths.iter().any(|path| path.contains("calls")),
            "negative control must blank tools.calls without a ledger entry: {paths:?}"
        );
        assert!(
            paths.iter().any(|path| path.contains("messages")),
            "negative control must blank transcript messages without a ledger entry: {paths:?}"
        );
    }

    #[test]
    fn preview_of_sanitized_bundle_is_identity_and_ledger_complete() {
        let bundle = sanitized_bundle();
        assert_eq!(
            plan_redaction_preview(&bundle).expect("plan"),
            PreviewPlan::Identity
        );
        assert!(
            unledgered_content_blanks(&bundle, &bundle).is_empty(),
            "identity preview must not invent unledgered blanks"
        );
        assert!(malformed_redaction_entries(&bundle).is_empty());
        assert_eq!(redaction_entries(&bundle)[0].class, "sensitive_field");
        assert_eq!(redaction_entries(&bundle)[0].action, "replaced");
    }

    #[test]
    fn preview_of_run_record_delegates_to_the_sanitizer() {
        let run = json!({"_type": RUN_RECORD_TYPE, "id": "run-1", "task": "ship it"});
        assert_eq!(
            plan_redaction_preview(&run).expect("plan"),
            PreviewPlan::Sanitize
        );
        let projected = json!({"_type": HARN_RUN_TYPE, "id": "run-1", "task": "ship it"});
        assert_eq!(
            plan_redaction_preview(&projected).expect("projected Harn run"),
            PreviewPlan::Sanitize
        );
    }

    #[test]
    fn preview_of_local_bundle_delegates_to_the_sanitizer() {
        let mut bundle = sanitized_bundle();
        bundle["redaction"]["mode"] = json!("local");
        assert_eq!(
            plan_redaction_preview(&bundle).expect("plan"),
            PreviewPlan::Sanitize
        );
        assert_eq!(
            embedded_run_record(&bundle).expect("run")["task"],
            "Goal: ship a small feature end-to-end"
        );
    }

    #[test]
    fn export_of_a_session_bundle_is_denied() {
        let kind = classify_session_document(&sanitized_bundle()).expect("kind");
        let error = deny_export_of_session_bundle(&kind).expect_err("denied");
        assert!(error.to_string().contains("not a session bundle"));
    }

    #[test]
    fn missing_type_is_treated_as_a_run_record() {
        assert_eq!(
            classify_session_document(&json!({"id": "x"})).expect("kind"),
            SessionDocumentKind::RunRecord
        );
    }

    #[test]
    fn unknown_type_is_malformed() {
        let error = classify_session_document(&json!({"_type": "notepad"})).expect_err("malformed");
        assert!(error
            .to_string()
            .contains("unsupported session document type"));
    }

    #[test]
    fn empty_and_non_json_are_malformed() {
        assert!(parse_session_document("").is_err());
        assert!(parse_session_document("not-json").is_err());
    }

    #[test]
    fn ledgered_blank_is_not_a_gap() {
        let before = json!({"source": {"task": "secret goal"}, "redaction": {"entries": []}});
        let after = json!({
            "source": {"task": ""},
            "redaction": {
                "entries": [{
                    "path": "$.source.task",
                    "class": "sensitive_field",
                    "action": "replaced"
                }]
            }
        });
        assert!(unledgered_content_blanks(&before, &after).is_empty());
    }

    #[test]
    fn malformed_entries_require_class_and_action() {
        let value = json!({
            "redaction": {
                "entries": [
                    {"path": "$.source.task"},
                    {"path": "$.ok", "class": "sensitive_field", "action": "replaced"}
                ]
            }
        });
        assert_eq!(
            malformed_redaction_entries(&value),
            vec!["$.redaction.entries[0]".to_string()]
        );
    }
}
