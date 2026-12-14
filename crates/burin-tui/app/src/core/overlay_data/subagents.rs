use serde_json::{json, Map, Value};

use burin_tui_util::harn_driver;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SubagentPane {
    pub session_id: Option<String>,
    pub summary: Option<String>,
    pub total_workers: usize,
    pub rows: Vec<SubagentPaneRow>,
    pub last_handoff: Option<SubagentHandoffPane>,
    pub empty_message: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SubagentPaneRow {
    pub handle: String,
    pub title: String,
    pub detail: String,
}

#[derive(Clone, Debug, PartialEq)]
pub struct SubagentWorkerUpdate {
    pub session_id: String,
    pub handle: String,
    pub name: String,
    pub task: String,
    pub mode: String,
    pub event: String,
    pub status: String,
    pub metadata: Value,
    pub audit: Option<Value>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SubagentHandoffPane {
    pub handle: String,
    pub status: String,
    pub summary: String,
    pub workspace_anchor: Option<String>,
    pub budget: Option<String>,
    pub confidence: Option<String>,
    pub evidence_refs: Vec<String>,
    pub nested: Vec<SubagentNestedHandoffRow>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SubagentNestedHandoffRow {
    pub depth: usize,
    pub handle: String,
    pub summary: String,
}

pub fn subagent_pane(project_root: &str, session_id: Option<&str>) -> SubagentPane {
    let mut extra = Map::new();
    extra.insert("status".to_string(), json!("all"));
    if let Some(session_id) = session_id.filter(|id| !id.trim().is_empty()) {
        extra.insert("session_id".to_string(), json!(session_id));
    }
    match harn_driver::run_pipeline(
        project_root,
        "subagents-list",
        &["list".to_string()],
        true,
        &extra,
    ) {
        Ok(value) => subagent_pane_from_value(session_id, &value),
        Err(error) => SubagentPane {
            session_id: session_id.map(ToString::to_string),
            empty_message: burin_tui_util::localized_format!(
                "Could not load subagent state: {error}",
                error = error
            ),
            ..SubagentPane::default()
        },
    }
}

pub fn subagent_pane_from_value(session_id: Option<&str>, value: &Value) -> SubagentPane {
    let payload = decoded_harn_payload(value);
    let workers = payload
        .get("workers")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let rows = workers.iter().filter_map(subagent_row).collect::<Vec<_>>();
    let status = text_at(&payload, &["status"]).unwrap_or_else(|| "all".to_string());
    let returned_session = text_at(&payload, &["session_id"])
        .filter(|id| !id.is_empty())
        .or_else(|| session_id.map(ToString::to_string));
    SubagentPane {
        session_id: returned_session,
        summary: Some(format!("Source: Harn subagent registry ({status})")),
        total_workers: workers.len(),
        empty_message: if rows.is_empty() {
            burin_tui_util::localization::translate("No subagents are registered for this session.")
                .to_string()
        } else {
            String::new()
        },
        rows,
        last_handoff: None,
    }
}

pub fn apply_subagent_worker_update(pane: &mut SubagentPane, update: &SubagentWorkerUpdate) {
    let Some(row) = subagent_row(&worker_value_from_update(update)) else {
        return;
    };
    pane.session_id = Some(update.session_id.clone());
    pane.summary = Some("Source: Harn subagent registry + live worker updates".to_string());
    pane.empty_message.clear();
    if let Some(existing) = pane
        .rows
        .iter_mut()
        .find(|existing| existing.handle == row.handle)
    {
        *existing = row;
    } else {
        pane.rows.push(row);
        pane.rows
            .sort_by(|left, right| left.handle.cmp(&right.handle));
    }
    pane.total_workers = pane.rows.len();
}

pub fn subagent_handoff_from_value(value: &Value) -> Option<SubagentHandoffPane> {
    let payload = decoded_harn_payload(value);
    let handoff = payload.get("handoff").unwrap_or(&payload);
    let handle = text_at(&payload, &["worker_id"])
        .or_else(|| text_at(&payload, &["handle"]))
        .or_else(|| text_at(handoff, &["metadata", "worker_id"]))
        .unwrap_or_else(|| "subagent".to_string());
    let status = text_at(&payload, &["status"]).unwrap_or_else(|| "stopped".to_string());
    let summary = text_at(&payload, &["summary"])
        .or_else(|| text_at(handoff, &["reason"]))
        .or_else(|| text_at(handoff, &["metadata", "outcome"]))
        .filter(|value| !value.trim().is_empty())?;
    let workspace_anchor = workspace_anchor_label(handoff);
    let budget = budget_label(handoff);
    let confidence = confidence_label(handoff);
    let evidence_refs = handoff
        .get("evidence_refs")
        .and_then(Value::as_array)
        .map(|refs| {
            refs.iter()
                .filter_map(evidence_ref_label)
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();
    let mut nested = Vec::new();
    if let Some(children) = payload.get("children").and_then(Value::as_array) {
        for child in children {
            collect_nested_handoffs(child, 1, &mut nested);
        }
    }
    Some(SubagentHandoffPane {
        handle,
        status,
        summary,
        workspace_anchor,
        budget,
        confidence,
        evidence_refs,
        nested,
    })
}

pub fn subagent_takeover_prompt(handoff: &SubagentHandoffPane, actor: &str) -> String {
    let actor_label = match actor {
        "user" | "me" => "human user",
        _ => "parent agent",
    };
    let mut lines = vec![
        format!(
            "Take over stopped subagent {} using its typed Harn handoff summary.",
            handoff.handle
        ),
        format!("Takeover actor: {actor_label}."),
        format!("Stop status: {}.", handoff.status),
        format!("Summary: {}", handoff.summary),
    ];
    if let Some(anchor) = &handoff.workspace_anchor {
        lines.push(burin_tui_util::localized_format!(
            "Workspace anchor: {anchor}",
            anchor = anchor
        ));
    }
    if let Some(budget) = &handoff.budget {
        lines.push(burin_tui_util::localized_format!(
            "Budget remaining: {budget}",
            budget = budget
        ));
    }
    if let Some(confidence) = &handoff.confidence {
        lines.push(burin_tui_util::localized_format!(
            "Confidence: {confidence}",
            confidence = confidence
        ));
    }
    if !handoff.evidence_refs.is_empty() {
        lines.push(burin_tui_util::localization::translate("Evidence refs:").to_string());
        for evidence in &handoff.evidence_refs {
            lines.push(format!("- {evidence}"));
        }
    }
    if !handoff.nested.is_empty() {
        lines.push(
            burin_tui_util::localization::translate("Nested subagent summaries:").to_string(),
        );
        for row in &handoff.nested {
            let indent = "  ".repeat(row.depth.saturating_sub(1));
            lines.push(format!("{indent}- {}: {}", row.handle, row.summary));
        }
    }
    lines.push(
        burin_tui_util::localization::translate("Use this typed handoff for takeover; do not scrape the raw child transcript unless the typed evidence is insufficient.")
            .to_string(),
    );
    lines.join("\n")
}

fn decoded_harn_payload(value: &Value) -> Value {
    match value {
        Value::String(raw) => serde_json::from_str(raw).unwrap_or_else(|_| value.clone()),
        _ => value.clone(),
    }
}

fn value_text(value: &Value) -> Option<String> {
    match value {
        Value::String(text) => Some(text.trim().to_string()),
        Value::Number(number) => Some(number.to_string()),
        Value::Bool(flag) => Some(flag.to_string()),
        _ => None,
    }
    .filter(|text| !text.is_empty())
}

fn text_at(value: &Value, path: &[&str]) -> Option<String> {
    let mut current = value;
    for key in path {
        current = current.get(*key)?;
    }
    value_text(current)
}

fn first_text_at(value: &Value, paths: &[&[&str]]) -> Option<String> {
    paths.iter().find_map(|path| text_at(value, path))
}

fn subagent_row(worker: &Value) -> Option<SubagentPaneRow> {
    let handle = first_text_at(
        worker,
        &[
            &["id"],
            &["handle"],
            &["worker_id"],
            &["metadata", "worker_id"],
        ],
    )?;
    let status = text_at(worker, &["status"]).unwrap_or_else(|| "unknown".to_string());
    let name = first_text_at(
        worker,
        &[&["name"], &["worker_name"], &["metadata", "name"]],
    )
    .unwrap_or_else(|| "subagent".to_string());
    let task = first_text_at(
        worker,
        &[&["task"], &["worker_task"], &["metadata", "task"]],
    )
    .unwrap_or_else(|| "(no task recorded)".to_string());
    let session_id = first_text_at(
        worker,
        &[
            &["session_id"],
            &["metadata", "session_id"],
            &["audit", "session_id"],
            &["provenance", "session_id"],
        ],
    );
    let parent_id = first_text_at(
        worker,
        &[
            &["parent_session_id"],
            &["metadata", "parent_session_id"],
            &["audit", "parent_session_id"],
            &["provenance", "parent_session_id"],
        ],
    );
    let mut detail = vec![format!("status {status}"), format!("task {task}")];
    if let Some(session_id) = session_id {
        detail.push(format!("session {session_id}"));
    }
    if let Some(parent_id) = parent_id {
        detail.push(format!("parent {parent_id}"));
    }
    if let Some(anchor) = worker_anchor_label(worker) {
        detail.push(anchor);
    }
    if let Some(verbs) = subagent_verbs_label(&status) {
        detail.push(format!("verbs {verbs}"));
    }
    Some(SubagentPaneRow {
        handle: handle.clone(),
        title: format!("{name} ({handle})"),
        detail: detail.join(" | "),
    })
}

fn worker_value_from_update(update: &SubagentWorkerUpdate) -> Value {
    let mut worker = Map::new();
    worker.insert("id".to_string(), json!(&update.handle));
    worker.insert("handle".to_string(), json!(&update.handle));
    worker.insert("name".to_string(), json!(&update.name));
    worker.insert("task".to_string(), json!(&update.task));
    worker.insert("status".to_string(), json!(&update.status));
    worker.insert("mode".to_string(), json!(&update.mode));
    worker.insert("event".to_string(), json!(&update.event));
    worker.insert("metadata".to_string(), update.metadata.clone());
    if let Some(audit) = &update.audit {
        worker.insert("audit".to_string(), audit.clone());
    }
    Value::Object(worker)
}

fn subagent_verbs_label(status: &str) -> Option<&'static str> {
    match status.trim() {
        "completed" | "failed" | "cancelled" | "stopped" => None,
        "suspended" => Some("resume,cancel"),
        _ => Some("pause,cancel,stop"),
    }
}

fn worker_anchor_label(worker: &Value) -> Option<String> {
    first_text_at(
        worker,
        &[
            &["workspace_anchor", "primary"],
            &["anchor", "primary"],
            &["metadata", "workspace_anchor", "primary"],
            &["metadata", "anchor", "primary"],
            &["worktree"],
            &["worktree_path"],
            &["metadata", "worktree"],
            &["metadata", "worktree_path"],
        ],
    )
    .map(|anchor| format!("anchor {anchor}"))
}

fn workspace_anchor_label(handoff: &Value) -> Option<String> {
    first_text_at(
        handoff,
        &[
            &["metadata", "workspace_anchor", "primary"],
            &["metadata", "workspace_anchor", "worktree"],
            &["metadata", "worktree"],
            &["metadata", "worktree_path"],
            &["workspace_anchor", "primary"],
            &["worktree"],
            &["worktree_path"],
        ],
    )
}

fn budget_label(handoff: &Value) -> Option<String> {
    if let Some(tokens) = text_at(handoff, &["budget_remaining", "tokens"]) {
        return Some(burin_tui_util::localized_format!(
            "{tokens} token(s)",
            tokens = tokens
        ));
    }
    let budget = text_at(handoff, &["metadata", "token_budget"]);
    let used = text_at(handoff, &["metadata", "tokens_used"]);
    match (budget, used) {
        (Some(budget), Some(used)) => Some(burin_tui_util::localized_format!(
            "{used}/{budget} token(s) used",
            budget = budget,
            used = used
        )),
        (Some(budget), None) => Some(burin_tui_util::localized_format!(
            "{budget} token budget",
            budget = budget
        )),
        _ => None,
    }
}

fn confidence_label(handoff: &Value) -> Option<String> {
    handoff.get("confidence").and_then(|value| {
        value.as_f64().map(|score| {
            if score <= 1.0 {
                format!("{:.0}%", score * 100.0)
            } else {
                format!("{score:.2}")
            }
        })
    })
}

fn evidence_ref_label(value: &Value) -> Option<String> {
    let mut parts = Vec::new();
    for key in ["kind", "label", "path", "artifact_id"] {
        if let Some(text) = text_at(value, &[key]) {
            parts.push(text);
        }
    }
    (!parts.is_empty()).then(|| parts.join(" "))
}

fn collect_nested_handoffs(value: &Value, depth: usize, rows: &mut Vec<SubagentNestedHandoffRow>) {
    let payload = decoded_harn_payload(value);
    let handoff = payload.get("handoff").unwrap_or(&payload);
    let handle = text_at(&payload, &["worker_id"])
        .or_else(|| text_at(handoff, &["metadata", "worker_id"]))
        .unwrap_or_else(|| "subagent".to_string());
    let summary = text_at(&payload, &["summary"])
        .or_else(|| text_at(handoff, &["reason"]))
        .or_else(|| text_at(handoff, &["metadata", "outcome"]))
        .unwrap_or_else(|| "(no summary)".to_string());
    rows.push(SubagentNestedHandoffRow {
        depth,
        handle,
        summary,
    });
    if let Some(children) = payload.get("children").and_then(Value::as_array) {
        for child in children {
            collect_nested_handoffs(child, depth + 1, rows);
        }
    }
}
