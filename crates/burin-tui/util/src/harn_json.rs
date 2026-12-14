use anyhow::{anyhow, Result};
use serde_json::Value;

use crate::json::bool_field;

/// Parse Harn JSON output. Prefer a standard `{ ok, data, error, warnings }`
/// envelope when present; otherwise accept raw JSON payloads used by older or
/// specialized commands.
pub fn parse_harn_json_payload(stdout: &str) -> Result<Value> {
    let trimmed = stdout.trim();
    if !trimmed.is_empty() {
        if let Ok(value) = serde_json::from_str::<Value>(trimmed) {
            return if is_harn_envelope(&value) {
                unwrap_harn_envelope_value(&value)
            } else {
                Ok(value)
            };
        }
    }

    let values = stdout
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .filter_map(|line| serde_json::from_str::<Value>(line).ok())
        .filter(Value::is_object)
        .collect::<Vec<_>>();
    let last_envelope = values.iter().rev().find(|value| is_harn_envelope(value));
    if let Some(envelope) = last_envelope {
        if !bool_field(envelope, "ok") {
            return unwrap_harn_envelope_value(envelope);
        }
    }
    if let Some(payload) = values
        .iter()
        .rev()
        .filter(|value| is_harn_envelope(value))
        .find_map(harn_stream_payload)
    {
        return Ok(payload);
    }
    match values.into_iter().next_back() {
        Some(value) if is_harn_envelope(&value) => unwrap_harn_envelope_value(&value),
        Some(value) => Ok(value),
        None => Err(anyhow!("harn --json output did not contain JSON")),
    }
}

/// Unwrap the standard harn `--json` envelope `{ ok, data, error, warnings }`.
pub fn unwrap_harn_envelope(stdout: &str) -> Result<Value> {
    // harn may print log lines before the JSON; take the last non-empty line
    // that parses as a JSON object (the envelope).
    let envelope = stdout
        .lines()
        .rev()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .find_map(|line| {
            serde_json::from_str::<Value>(line)
                .ok()
                .filter(Value::is_object)
        })
        .ok_or_else(|| anyhow!("harn --json output did not contain a JSON envelope"))?;

    unwrap_harn_envelope_value(&envelope)
}

fn is_harn_envelope(value: &Value) -> bool {
    value
        .as_object()
        .map(|object| object.contains_key("ok") && object.contains_key("data"))
        .unwrap_or(false)
}

fn harn_stream_payload(envelope: &Value) -> Option<Value> {
    let data = envelope.get("data")?;
    match data.get("event_type").and_then(Value::as_str) {
        Some("stdout") => data
            .get("payload")
            .and_then(Value::as_str)
            .and_then(nonempty_payload_value),
        Some("result") => data.get("value").filter(|value| !value.is_null()).cloned(),
        _ => None,
    }
}

fn nonempty_payload_value(payload: &str) -> Option<Value> {
    let trimmed = payload.trim();
    if trimmed.is_empty() {
        return None;
    }
    serde_json::from_str::<Value>(trimmed)
        .ok()
        .or_else(|| Some(Value::String(trimmed.to_string())))
}

fn unwrap_harn_envelope_value(envelope: &Value) -> Result<Value> {
    let obj = envelope
        .as_object()
        .ok_or_else(|| anyhow!("harn --json envelope was not an object"))?;
    let ok = bool_field(envelope, "ok");
    if !ok {
        let message = obj
            .get("error")
            .and_then(|error| error.get("message"))
            .and_then(Value::as_str)
            .unwrap_or("harn returned ok=false");
        return Err(anyhow!("{message}"));
    }
    match obj.get("data") {
        Some(Value::Null) | None => Err(anyhow!(
            "harn --json envelope was ok=true but data was missing"
        )),
        Some(data) => Ok(data.clone()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn parse_harn_json_stream_prefers_stdout_payload_over_null_result() {
        let payload = json!({
            "kind": "skill_activation_explain",
            "rendered_names": ["zsh-scripting"],
            "project_skill_catalog_included_total": 1
        })
        .to_string();
        let stdout_event = json!({
            "schemaVersion": 1,
            "ok": true,
            "data": {
                "event_type": "stdout",
                "seq": 1,
                "payload": format!("{payload}\n")
            },
            "error": null,
            "warnings": []
        });
        let result_event = json!({
            "schemaVersion": 1,
            "ok": true,
            "data": {
                "event_type": "result",
                "seq": 2,
                "value": null,
                "exit_code": 0
            },
            "error": null,
            "warnings": []
        });

        let parsed = parse_harn_json_payload(&format!(
            "[harn] log line\n{stdout_event}\n{result_event}\n"
        ))
        .expect("parse stream payload");

        assert_eq!(parsed["kind"], json!("skill_activation_explain"));
        assert_eq!(parsed["rendered_names"], json!(["zsh-scripting"]));
    }

    #[test]
    fn parse_harn_json_stream_uses_non_null_result_value_without_stdout_payload() {
        let result_event = json!({
            "schemaVersion": 1,
            "ok": true,
            "data": {
                "event_type": "result",
                "seq": 1,
                "value": {"ok": true, "marker": 7},
                "exit_code": 0
            },
            "error": null,
            "warnings": []
        });

        let parsed = parse_harn_json_payload(&format!("{result_event}\n"))
            .expect("parse single result event");

        assert_eq!(parsed["event_type"], json!("result"));
        assert_eq!(parsed["value"], json!({"ok": true, "marker": 7}));

        let stream = parse_harn_json_payload(&format!("[harn] log line\n{result_event}\n"))
            .expect("parse stream result value");

        assert_eq!(stream, json!({"ok": true, "marker": 7}));
    }
}
