use serde_json::Value;

/// Render a workflow inbox payload for an interactive TUI notice.
pub fn render_inbox_notice(value: &Value) -> String {
    if let Some(usage) = value.get("usage").and_then(Value::as_str) {
        return usage.to_string();
    }
    let items = value
        .get("items")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    if items.is_empty() {
        return crate::localization::translate("Workflow inbox: no notifications.").to_string();
    }

    let summary = value.get("summary").unwrap_or(&Value::Null);
    let total = summary.get("total").and_then(Value::as_i64).unwrap_or(0);
    let failed = summary.get("failed").and_then(Value::as_i64).unwrap_or(0);
    let dlq = summary.get("dlq").and_then(Value::as_i64).unwrap_or(0);
    let catchup = summary.get("catchup").and_then(Value::as_i64).unwrap_or(0);
    let completed = summary
        .get("completed")
        .and_then(Value::as_i64)
        .unwrap_or(0);
    let mut lines = vec![localized_format!("Workflow inbox: {total} notification(s) ({failed} failed, {dlq} DLQ, {catchup} catch-up, {completed} completed).", catchup = catchup, completed = completed, dlq = dlq, failed = failed, total = total)];

    let limit = 10;
    for item in items.iter().take(limit) {
        let kind = item
            .get("kind")
            .and_then(Value::as_str)
            .unwrap_or("workflow");
        let title = item
            .get("title")
            .and_then(Value::as_str)
            .unwrap_or(crate::localization::translate("Workflow notification"));
        let id = item.get("id").and_then(Value::as_str).unwrap_or("-");
        lines.push(format!("- [{kind}] {title} ({id})"));
        if let Some(detail) = item.get("detail").and_then(Value::as_str) {
            if !detail.trim().is_empty() {
                lines.push(format!("  {detail}"));
            }
        }
    }
    if items.len() > limit {
        lines.push(localized_format!(
            "... {} more notification(s).",
            items.len() - limit
        ));
    }
    lines.push(
        crate::localization::translate(
            "Use /workflow supervisor status <id>, /workflow supervisor replay <dlq-id>, \
         or /workflow supervisor catchup --apply for actions.",
        )
        .to_string(),
    );
    lines.join("\n")
}
