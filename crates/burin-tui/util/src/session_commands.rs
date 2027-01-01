//! Shared saved-session command helpers.
//!
//! The interactive `/session` command and headless `sessions` subcommand both
//! project Harn's canonical session store. Keep the product JSON response shape
//! here so the two surfaces do not drift.

use std::path::{Path, PathBuf};

use anyhow::{anyhow, bail, Context, Result};
use futures::executor::block_on;
use harn_session_store::{SessionStore, UpdateSession};
use serde_json::{json, Map, Value};

use crate::harn_driver::{self, usage_err};
use crate::harn_view;
use crate::session_catalog::{self, SessionCatalogEntry};

pub fn run_session_command(project_root: &str, args: &[String]) -> Result<Value> {
    let action = args.first().map(String::as_str).unwrap_or("list");
    match action {
        "list" => list_sessions(project_root),
        "inspect" | "show" | "status" => {
            let target = args
                .get(1)
                .map(String::as_str)
                .ok_or_else(|| usage_err("session inspect requires a session id or id prefix."))?;
            inspect_session(project_root, target)
        }
        other => Err(usage_err(&format!(
            "session action \"{other}\" needs a live runtime or harn binary; supported now: list | inspect."
        ))),
    }
}

pub fn resolve_session_target(project_root: &str, target: &str) -> Result<SessionCatalogEntry> {
    let target = target.trim();
    if target.is_empty() {
        return Err(usage_err(
            "session target requires a session id or id prefix.",
        ));
    }
    let catalog =
        session_catalog::load_project_sessions(project_root, session_catalog::MAX_SESSION_LIMIT)?;
    if catalog.entries.is_empty() {
        return Err(anyhow!(
            "no saved sessions in {}",
            session_catalog::canonical_session_store_path(project_root).display()
        ));
    }
    // Exact match against either the canonical id or the short, human-friendly
    // handle. Short ids are what a user reads off a bug report or `/session`
    // output, so they must resolve directly.
    if let Some(entry) = catalog
        .entries
        .iter()
        .find(|entry| entry.id == target || entry.short_id == target)
    {
        return Ok(entry.clone());
    }
    let matches = catalog
        .entries
        .into_iter()
        .filter(|entry| entry.id.starts_with(target) || entry.short_id.starts_with(target))
        .collect::<Vec<_>>();
    match matches.as_slice() {
        [entry] => Ok(entry.clone()),
        [] => Err(anyhow!("no saved conversation matches \"{target}\"")),
        entries => {
            let ids = entries
                .iter()
                .take(5)
                .map(|entry| entry.id.as_str())
                .collect::<Vec<_>>()
                .join(", ");
            Err(anyhow!(
                "session id prefix \"{target}\" is ambiguous: {ids}"
            ))
        }
    }
}

/// Pin a user-chosen title on a saved session.
///
/// Auto-titling writes deliberately omit `title_pinned`, so the Harn store
/// keeps this choice stable when the next turn updates session metadata.
pub fn rename_session(project_root: &str, target: &str, title: &str) -> Result<String> {
    let title = normalize_session_title(title)?;
    let entry = resolve_session_target(project_root, target)?;
    let database = session_catalog::canonical_session_store_path(project_root);
    let store =
        session_catalog::open_canonical_store(&database).context("open canonical session store")?;
    block_on(store.update(
        &entry.id,
        UpdateSession {
            title: Some(title.clone()),
            title_pinned: Some(true),
            ..UpdateSession::default()
        },
    ))
    .with_context(|| format!("rename session {}", entry.id))?;
    Ok(title)
}

/// The result of a confirmed session deletion.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DeletedSession {
    pub id: String,
    pub label: String,
    pub removed_legacy_artifacts: Vec<PathBuf>,
}

/// Permanently remove a saved session from the canonical store and clean up
/// the old sidecar projections that may still exist in older workspaces.
pub fn delete_session(project_root: &str, target: &str) -> Result<DeletedSession> {
    let entry = resolve_session_target(project_root, target)?;
    let label = session_display_label(&entry);
    let database = session_catalog::canonical_session_store_path(project_root);
    let store =
        session_catalog::open_canonical_store(&database).context("open canonical session store")?;
    block_on(store.hard_delete(&entry.id))
        .with_context(|| format!("delete session {}", entry.id))?;

    let mut removed_legacy_artifacts = Vec::new();
    for path in legacy_session_artifacts(project_root, &entry.id) {
        match std::fs::remove_file(&path) {
            Ok(()) => removed_legacy_artifacts.push(path),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(error).with_context(|| format!("remove {}", path.display())),
        }
    }

    Ok(DeletedSession {
        id: entry.id,
        label,
        removed_legacy_artifacts,
    })
}

fn normalize_session_title(title: &str) -> Result<String> {
    let normalized = title.split_whitespace().collect::<Vec<_>>().join(" ");
    if normalized.is_empty() {
        bail!("session title cannot be empty")
    }
    Ok(normalized.chars().take(80).collect())
}

fn legacy_session_artifacts(project_root: &str, session_id: &str) -> Vec<PathBuf> {
    // Session ids are generated by Harn, but do not let an imported or
    // malformed id turn sidecar cleanup into a path traversal operation.
    // Nor through a link: what lies behind one is not this project's history.
    if Path::new(session_id).components().count() != 1
        || crate::burin_dir::linked_folder(project_root, "conversations").is_some()
    {
        return Vec::new();
    }
    let directory = session_catalog::conversations_dir(project_root);
    [
        ".json",
        ".ndjson",
        ".feedback.jsonl",
        ".feedback.jsonl.lock",
    ]
    .into_iter()
    .map(|suffix| directory.join(format!("{session_id}{suffix}")))
    .collect()
}

pub fn session_display_label(entry: &SessionCatalogEntry) -> String {
    entry
        .title
        .as_deref()
        .map(str::trim)
        .filter(|title| !crate::session_title::is_unnamed(title))
        .map(|title| format!("{title} ({})", entry.id))
        .unwrap_or_else(|| entry.id.clone())
}

pub fn render_session_notice(value: &Value) -> String {
    if let Some(sessions) = value.get("sessions").and_then(Value::as_array) {
        if sessions.is_empty() {
            return crate::localization::translate(
                "No saved conversations found for this project.",
            )
            .to_string();
        }
        let mut lines = vec![localized_format!("Saved sessions: {}", sessions.len())];
        for session in sessions.iter().take(10) {
            let short = session
                .get("short_id")
                .and_then(Value::as_str)
                .filter(|short| !short.is_empty());
            let id = session
                .get("id")
                .and_then(Value::as_str)
                .unwrap_or("<unknown>");
            let title = session
                .get("title")
                .and_then(Value::as_str)
                .filter(|title| !crate::session_title::is_unnamed(title))
                .unwrap_or(crate::session_title::UNNAMED_SESSION);
            let updated = session
                .get("last_event_at")
                .and_then(Value::as_str)
                .unwrap_or("unknown time");
            // Lead with the short, readable handle; keep the canonical id for
            // copy/paste into a bug report or another surface.
            let handle = session_handle(id, short);
            lines.push(format!("- {handle}: {title} ({updated})"));
        }
        return lines.join("\n");
    }
    if let Some(id) = value.get("id").and_then(Value::as_str) {
        let title = value
            .get("title")
            .and_then(Value::as_str)
            .filter(|title| !crate::session_title::is_unnamed(title))
            .unwrap_or(crate::session_title::UNNAMED_SESSION);
        let updated = value
            .get("last_event_at")
            .and_then(Value::as_str)
            .unwrap_or("unknown time");
        let mut lines = Vec::new();
        let handle = session_handle(id, value.get("short_id").and_then(Value::as_str));
        lines.push(localized_format!(
            "Session {handle}: {title}",
            handle = handle,
            title = title
        ));
        lines.push(localized_format!(
            "Last event: {updated}",
            updated = updated
        ));
        if let Some(evidence) = value.pointer("/harn_view/evidence") {
            lines.push(String::new());
            lines.push(render_execution_evidence_block(evidence));
        }
        if let Some(debug) = value.get("debug_info") {
            lines.push(String::new());
            lines.push(
                crate::localization::translate("Debug info (paste into a bug report):").to_string(),
            );
            lines.push(render_debug_info_block(debug));
        }
        return lines.join("\n");
    }
    value.to_string()
}

fn render_execution_evidence_block(evidence: &Value) -> String {
    if !evidence
        .get("present")
        .and_then(Value::as_bool)
        .unwrap_or(false)
    {
        return crate::localization::translate("Execution evidence: not recorded.").to_string();
    }

    let mut lines = vec![crate::localization::translate("Execution evidence:").to_string()];
    if let Some(execution_id) = evidence.get("execution_id").and_then(Value::as_str) {
        lines.push(localized_format!(
            "  Execution id: {execution_id}",
            execution_id = execution_id
        ));
    }
    let span_count = evidence
        .get("span_count")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let trace_count = evidence
        .get("trace_count")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let root_span_count = evidence
        .get("root_span_count")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    lines.push(localized_format!(
        "  Spans: {span_count} across {trace_count} traces ({root_span_count} roots)",
        root_span_count = root_span_count,
        span_count = span_count,
        trace_count = trace_count
    ));

    match evidence
        .get("flight_recording")
        .filter(|value| !value.is_null())
    {
        Some(recording) => {
            let retained = recording
                .get("retained_events")
                .and_then(Value::as_u64)
                .unwrap_or(0);
            let dropped = recording
                .get("dropped_events")
                .and_then(Value::as_u64)
                .unwrap_or(0);
            let value_policy = recording
                .get("value_policy")
                .and_then(Value::as_str)
                .unwrap_or(crate::localization::translate("unknown"));
            let byte_length = recording
                .get("byte_length")
                .and_then(Value::as_u64)
                .unwrap_or(0);
            let format = recording
                .get("format")
                .and_then(Value::as_str)
                .unwrap_or(crate::localization::translate("unknown"));
            lines.push(localized_format!("  Flight recorder: {retained} retained, {dropped} dropped, values {value_policy}, {byte_length} bytes ({format})", byte_length = byte_length, dropped = dropped, format = format, retained = retained, value_policy = value_policy));
            if let Some(hash) = recording.get("content_hash").and_then(Value::as_str) {
                lines.push(localized_format!(
                    "  Flight recording hash: {hash}",
                    hash = hash
                ));
            }
        }
        None => lines
            .push(crate::localization::translate("  Flight recorder: not recorded.").to_string()),
    }

    let gaps = evidence
        .get("gaps")
        .and_then(Value::as_array)
        .map(Vec::as_slice)
        .unwrap_or(&[]);
    if gaps.is_empty() {
        lines.push(crate::localization::translate("  Evidence gaps: none.").to_string());
    } else {
        lines.push(localized_format!("  Evidence gaps: {}", gaps.len()));
        for gap in gaps {
            let component = gap
                .get("component")
                .and_then(Value::as_str)
                .unwrap_or(crate::localization::translate("unknown"));
            let code = gap
                .get("code")
                .and_then(Value::as_str)
                .unwrap_or(crate::localization::translate("unknown"));
            let message = gap.get("message").and_then(Value::as_str).unwrap_or("");
            lines.push(format!("    {component}/{code}: {message}"));
        }
    }
    lines.join("\n")
}

fn session_handle(id: &str, short: Option<&str>) -> String {
    match short.map(str::trim).filter(|short| !short.is_empty()) {
        Some(short) if short != id => format!("{short} ({id})"),
        _ => id.to_string(),
    }
}

/// Render the shared session debug block as readable `key: value` lines, in a
/// stable order, skipping nulls. Used verbatim by the TUI `/session inspect`
/// text output. An IDE "Inspect session" panel is unbuilt; when it ships it
/// should render this same `debug_info` JSON rather than a second formatter.
fn render_debug_info_block(debug: &Value) -> String {
    const ORDER: &[(&str, &str)] = &[
        ("short_id", "Short id"),
        ("session_id", "Session id"),
        ("project", "Project"),
        ("harn_version", "Harn version"),
        ("model", "Model"),
        ("provider", "Provider"),
        ("mode", "Mode"),
        ("status", "Status"),
        ("error", "Error"),
        ("incomplete_reason", "Incomplete reason"),
        ("run_record", "Run record"),
    ];
    ORDER
        .iter()
        .filter_map(|(key, label)| {
            let field = debug.get(*key)?;
            let rendered = match field {
                Value::Null => return None,
                Value::String(text) if text.is_empty() => return None,
                Value::String(text) => text.clone(),
                other => other.to_string(),
            };
            let label = crate::localization::translate(label);
            Some(format!("  {label}: {rendered}"))
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn list_sessions(project_root: &str) -> Result<Value> {
    let catalog = session_catalog::load_project_sessions(
        project_root,
        session_catalog::DEFAULT_SESSION_LIMIT,
    )?;
    Ok(json!({
        "project": project_root,
        "sessions": catalog
            .entries
            .iter()
            .map(|entry| session_summary_from_catalog(project_root, entry))
            .collect::<Vec<_>>(),
    }))
}

fn session_summary_from_catalog(project_root: &str, entry: &SessionCatalogEntry) -> Value {
    json!({
        "id": entry.id,
        "short_id": entry.short_id,
        "project": project_root,
        "title": optional_string(&entry.title),
        "started_at": optional_string(&entry.created_at),
        "last_event_at": optional_string(&entry.updated_at),
        "status": optional_string(&entry.status),
        "message_count": entry
            .message_count
            .and_then(|count| u64::try_from(count).ok())
            .map(Value::from)
            .unwrap_or(Value::Null),
        "last_model": optional_string(&entry.model),
        "last_provider": optional_string(&entry.provider),
        "cost_usd_micros": entry.cost_usd_micros,
        "parent_session_id": optional_string(&entry.parent_session_id),
        "session_type": optional_string(&entry.session_type),
    })
}

fn optional_string(value: &Option<String>) -> Value {
    value
        .as_ref()
        .map(|value| Value::String(value.clone()))
        .unwrap_or(Value::Null)
}

fn inspect_session(project_root: &str, target: &str) -> Result<Value> {
    let entry = resolve_session_target(project_root, target)?;
    let mut summary = session_summary_from_catalog(project_root, &entry);
    if let Some(obj) = summary.as_object_mut() {
        let run_record_path = entry
            .last_run_record_path
            .as_deref()
            .map(|path| resolve_run_record_path(project_root, path));
        let mut paths = json!({ "session_store": entry.path.to_string_lossy() });
        if let Some(path) = &run_record_path {
            if let Some(paths) = paths.as_object_mut() {
                paths.insert(
                    "run_record".to_string(),
                    Value::String(path.to_string_lossy().into_owned()),
                );
            }
        }
        obj.insert("paths".to_string(), paths);
        obj.insert(
            "token_count".to_string(),
            entry.token_count.map(Value::from).unwrap_or(Value::Null),
        );
        obj.insert(
            "usage".to_string(),
            json!({
                "totalTokens": entry.token_count,
                "costUsd": entry.cost_usd_micros.map(|micros| micros as f64 / 1_000_000.0),
            }),
        );
        if let Some(path) = run_record_path {
            match load_run_view(project_root, &path) {
                Ok(view) => {
                    let payload = harn_view::inspect_payload(&view);
                    if let Some(status) = informative_run_status(&view.run.status) {
                        obj.insert("status".to_string(), Value::String(status.to_string()));
                    }
                    obj.insert("usage".to_string(), payload["usage"].clone());
                    if let Some(token_count) = run_view_token_count(&view) {
                        obj.insert("token_count".to_string(), Value::from(token_count));
                    }
                    obj.insert("harn_view".to_string(), payload);
                }
                Err(err) => {
                    obj.insert(
                        "harn_view_error".to_string(),
                        Value::String(err.to_string()),
                    );
                }
            }
        }
        // The bug-report-ready debug block: the handful of facts a dogfooder
        // should paste into an issue. Assembled ONCE here so `/session inspect`
        // (and a future IDE panel) render the same fields from one source.
        obj.insert(
            "debug_info".to_string(),
            session_debug_info(project_root, &summary_clone(obj)),
        );
    }
    Ok(summary)
}

/// Shallow snapshot of the summary object so the debug assembler can read the
/// fields the inspect pass already resolved (status/usage/harn_view) without
/// re-reading disk.
fn summary_clone(obj: &Map<String, Value>) -> Value {
    Value::Object(obj.clone())
}

/// Assemble the user-facing "session debug info" — the one block `/session
/// inspect` renders into a bug report. Pure projection over the already
/// resolved inspect summary plus the project-pinned harn version.
pub fn session_debug_info(project_root: &str, summary: &Value) -> Value {
    let pick = |key: &str| summary.get(key).cloned().unwrap_or(Value::Null);
    let harn_view = summary.get("harn_view");
    let mode = harn_view
        .and_then(|view| view.get("workflow_name"))
        .cloned()
        .unwrap_or(Value::Null);
    let run_record = harn_view
        .and_then(|view| view.get("run_path"))
        .and_then(Value::as_str)
        .filter(|path| !path.is_empty())
        .map(|path| Value::String(path.to_string()))
        .or_else(|| {
            summary
                .get("paths")
                .and_then(|paths| paths.get("run_record"))
                .cloned()
        })
        .unwrap_or(Value::Null);
    json!({
        "short_id": pick("short_id"),
        "session_id": pick("id"),
        "project": project_root,
        "harn_version": read_harn_version(project_root),
        "model": pick("last_model"),
        "provider": pick("last_provider"),
        "mode": mode,
        "status": pick("status"),
        "started_at": pick("started_at"),
        "last_event_at": pick("last_event_at"),
        "error": pick("error"),
        "incomplete_reason": pick("incomplete_reason"),
        "outcome_kind": pick("outcome_kind"),
        "run_record": run_record,
    })
}

/// The harn runtime version Burin actually uses is pinned in the project's
/// `.harn-version` file at the repo root. Read it best-effort; a missing file
/// is reported as null rather than failing the inspect.
/// Project-pinned harn runtime version from `.harn-version`, or `None` when the
/// file is absent or empty. Shared by session inspect and feedback capture so
/// both report the same pinned version from one place.
pub fn pinned_harn_version(project_root: &str) -> Option<String> {
    let path = Path::new(project_root).join(".harn-version");
    let text = std::fs::read_to_string(&path).ok()?;
    let trimmed = text.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

fn read_harn_version(project_root: &str) -> Value {
    pinned_harn_version(project_root).map_or(Value::Null, Value::String)
}

fn resolve_run_record_path(project_root: &str, raw_path: &str) -> PathBuf {
    let path = Path::new(raw_path);
    if path.is_absolute() {
        path.to_path_buf()
    } else {
        Path::new(project_root).join(path)
    }
}

fn load_run_view(project_root: &str, path: &Path) -> Result<harn_view::HarnRunView> {
    if let Ok(text) = std::fs::read_to_string(path) {
        if let Ok(value) = serde_json::from_str::<Value>(&text) {
            if let Ok(view) = harn_view::parse_run_view(value) {
                return Ok(view);
            }
        }
    }

    let args = vec![
        "runs".to_string(),
        "view".to_string(),
        path.to_string_lossy().into_owned(),
        "--json".to_string(),
    ];
    let value = harn_driver::run_native(project_root, &args, false)?;
    if let Some(error) = value.get("error").and_then(Value::as_str) {
        return Err(anyhow!(error.to_string()));
    }
    harn_view::parse_run_view(value)
}

fn run_view_token_count(view: &harn_view::HarnRunView) -> Option<u64> {
    let total = view.usage.input_tokens + view.usage.output_tokens;
    u64::try_from(total).ok().filter(|value| *value > 0)
}

/// A run projection may lack enough execution evidence to classify its own
/// status. In that case the canonical session lifecycle remains the stronger
/// fact and `inspect_session` keeps the catalog status already in its summary.
fn informative_run_status(status: &str) -> Option<&str> {
    let status = status.trim();
    (!status.is_empty() && status != "unknown").then_some(status)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::conversation_store::{
        persist_interactive_session_open, persist_interactive_turn, ConversationMetadata,
        InteractiveConversationSeed,
    };
    use crate::session_catalog::{canonical_session_store_path, load_project_sessions};
    use futures::executor::block_on;
    use harn_session_store::SessionStore;

    #[test]
    fn unknown_run_status_does_not_override_the_session_lifecycle() {
        assert_eq!(informative_run_status("unknown"), None);
        assert_eq!(informative_run_status("  "), None);
        assert_eq!(informative_run_status("failed"), Some("failed"));
    }

    #[test]
    fn inspect_saved_session_accepts_unavailable_run_timing() {
        let root = tempfile::tempdir().expect("root");
        let project = root.path().to_string_lossy().into_owned();
        persist_interactive_session_open(
            &project,
            &InteractiveConversationSeed {
                session_id: "unmeasured",
                parent_session_id: None,
                title: Some("Saved answer"),
                provider: "fixture",
                model: "fixture-model",
                source: "test",
            },
        )
        .expect("create session");
        let path = root.path().join(".harn-runs/unmeasured.json");
        std::fs::create_dir_all(path.parent().expect("run directory")).expect("run directory");
        std::fs::write(
            path,
            json!({
                "schema": "harn.run_view.v1",
                "schema_version": 1,
                "run": { "run_id": "unmeasured", "status": "completed" },
                "visible_text": "Saved answer",
                "usage": { "total_duration_ms": null, "call_count": 1 },
                "stages": [{ "usage": { "total_duration_ms": null } }]
            })
            .to_string(),
        )
        .expect("save run view");

        let inspected =
            run_session_command(&project, &["inspect".to_string(), "unmeasured".to_string()])
                .expect("inspect saved session");
        assert!(inspected.get("harn_view_error").is_none(), "{inspected}");
        assert_eq!(inspected["harn_view"]["visible_text"], "Saved answer");
        assert_eq!(inspected["usage"]["call_count"], 1);
        assert_eq!(inspected["usage"]["total_duration_ms"], Value::Null);
    }

    #[test]
    fn rename_pins_title_against_the_next_derived_turn_title() {
        let root = tempfile::tempdir().expect("root");
        let project = root.path().to_string_lossy().into_owned();
        persist_interactive_session_open(
            &project,
            &InteractiveConversationSeed {
                session_id: "rename-me",
                parent_session_id: None,
                title: Some("Initial task"),
                provider: "fixture",
                model: "fixture-model",
                source: "test",
            },
        )
        .expect("create session");

        assert_eq!(
            rename_session(&project, "rename-me", "  Fix   flaky retries  ").expect("rename"),
            "Fix flaky retries"
        );

        let database = canonical_session_store_path(&project);
        let store = crate::session_catalog::open_canonical_store(&database).expect("store");
        let renamed = block_on(store.describe("rename-me")).expect("renamed session");
        assert_eq!(renamed.title.as_deref(), Some("Fix flaky retries"));
        assert!(renamed.title_pinned);

        persist_interactive_turn(
            &project,
            &ConversationMetadata {
                session_id: "rename-me",
                parent_session_id: None,
                task: "A later derived title",
                provider: "fixture",
                model: "fixture-model",
                input_tokens: 1,
                output_tokens: 2,
                pipeline_logs: &[],
                pipeline_logs_dropped: 0,
            },
            "test",
        )
        .expect("persist later turn");

        let after_turn = block_on(store.describe("rename-me")).expect("session after turn");
        assert_eq!(after_turn.title.as_deref(), Some("Fix flaky retries"));
        assert!(after_turn.title_pinned);
    }

    #[test]
    fn delete_removes_canonical_session_and_legacy_sidecars() {
        let root = tempfile::tempdir().expect("root");
        let project = root.path().to_string_lossy().into_owned();
        persist_interactive_session_open(
            &project,
            &InteractiveConversationSeed {
                session_id: "delete-me",
                parent_session_id: None,
                title: Some("Disposable task"),
                provider: "fixture",
                model: "fixture-model",
                source: "test",
            },
        )
        .expect("create session");

        let sidecars = [
            ".json",
            ".ndjson",
            ".feedback.jsonl",
            ".feedback.jsonl.lock",
        ]
        .into_iter()
        .map(|suffix| {
            let path = crate::session_catalog::conversations_dir(&project)
                .join(format!("delete-me{suffix}"));
            std::fs::create_dir_all(path.parent().expect("sidecar directory"))
                .expect("sidecar directory");
            std::fs::write(&path, "legacy").expect("sidecar");
            path
        })
        .collect::<Vec<_>>();

        let deleted = delete_session(&project, "delete-me").expect("delete");
        assert_eq!(deleted.id, "delete-me");
        assert_eq!(deleted.removed_legacy_artifacts, sidecars);
        assert!(load_project_sessions(&project, 50)
            .expect("catalog")
            .entries
            .is_empty());
        assert!(sidecars.iter().all(|path| !path.exists()));
    }

    #[cfg(unix)]
    #[test]
    fn delete_removes_no_sidecar_behind_a_link() {
        let temp = tempfile::tempdir().expect("temp folder");
        let (project, other) = (temp.path().join("project"), temp.path().join("other"));
        std::fs::create_dir_all(project.join(".burin")).expect("project");
        std::fs::create_dir(&other).expect("other");
        let kept = other.join("delete-me.json");
        std::fs::write(&kept, "not ours").expect("file");
        let conversations = project.join(".burin/conversations");
        std::os::unix::fs::symlink(&other, &conversations).expect("link");
        let inside = std::fs::canonicalize(temp.path()).expect("temp folder");
        let target = std::fs::canonicalize(&conversations).expect("target");
        assert!(target.starts_with(inside));
        let project = project.to_string_lossy().into_owned();
        persist_interactive_session_open(
            &project,
            &InteractiveConversationSeed {
                session_id: "delete-me",
                parent_session_id: None,
                title: Some("Disposable task"),
                provider: "fixture",
                model: "fixture-model",
                source: "test",
            },
        )
        .expect("create session");

        let deleted = delete_session(&project, "delete-me").expect("delete");

        assert!(deleted.removed_legacy_artifacts.is_empty());
        assert!(kept.exists());
    }

    #[test]
    fn session_notice_renders_harn_owned_execution_evidence_and_gaps() {
        let notice = render_session_notice(&json!({
            "id": "session-1",
            "title": "Inspect evidence",
            "last_event_at": "2026-09-01T00:00:00Z",
            "harn_view": {
                "evidence": {
                    "present": true,
                    "execution_id": "hxe-1",
                    "span_count": 3,
                    "trace_count": 2,
                    "root_span_count": 2,
                    "flight_recording": {
                        "format": "harn.flight.v1",
                        "content_hash": "blake3:abc",
                        "byte_length": 42,
                        "retained_events": 7,
                        "dropped_events": 1,
                        "value_policy": "omitted"
                    },
                    "gaps": [{
                        "component": "trace_spans",
                        "code": "collector_failed",
                        "message": "One collector did not flush."
                    }]
                }
            }
        }));

        assert!(notice.contains("Execution id: hxe-1"));
        assert!(notice.contains("Spans: 3 across 2 traces (2 roots)"));
        assert!(notice.contains(
            "Flight recorder: 7 retained, 1 dropped, values omitted, 42 bytes (harn.flight.v1)"
        ));
        assert!(notice.contains("trace_spans/collector_failed: One collector did not flush."));
    }

    #[test]
    fn session_notice_does_not_present_missing_evidence_as_complete() {
        let notice = render_session_notice(&json!({
            "id": "legacy",
            "title": "Legacy session",
            "harn_view": {
                "evidence": {
                    "present": false,
                    "span_count": 0,
                    "flight_recording": null,
                    "gaps": []
                }
            }
        }));

        assert!(notice.contains("Execution evidence: not recorded."));
        assert!(!notice.contains("Evidence gaps: none."));
    }
}
