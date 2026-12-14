//! Strict stream boundary for Harn-owned connected-service setup events.

use std::io::BufRead;

use serde_json::Value;

use crate::{HarnConnectorSetupEvent, HarnConnectorSetupStage, HarnConnectorSetupStatus};

const EVENT_SCHEMA: &str = "harn.connector_setup.event.v1";
const MAX_EVENT_LINE_BYTES: usize = 64 * 1024;
const MAX_PRODUCT_COPY_BYTES: usize = 1_024;

/// Read and decode one newline-delimited setup event without ever buffering an
/// unbounded line. Invalid input is consumed through its newline so callers can
/// report the failure and continue with the next event.
pub fn read_connector_setup_event(
    reader: &mut impl BufRead,
) -> Result<Option<HarnConnectorSetupEvent>, String> {
    let mut bytes = Vec::with_capacity(1_024);
    let mut oversized = false;

    loop {
        let available = reader
            .fill_buf()
            .map_err(|_| "connector setup progress could not be read".to_string())?;
        if available.is_empty() {
            if bytes.is_empty() && !oversized {
                return Ok(None);
            }
            break;
        }

        let newline = available.iter().position(|byte| *byte == b'\n');
        let consumed = newline.map_or(available.len(), |index| index + 1);
        let content_len = newline.unwrap_or(available.len());
        if !oversized {
            if bytes.len().saturating_add(content_len) > MAX_EVENT_LINE_BYTES {
                oversized = true;
            } else {
                bytes.extend_from_slice(&available[..content_len]);
            }
        }
        reader.consume(consumed);
        if newline.is_some() {
            break;
        }
    }

    if oversized {
        return Err("connector setup progress event is too large".to_string());
    }
    if bytes.last() == Some(&b'\r') {
        bytes.pop();
    }
    let line = std::str::from_utf8(&bytes)
        .map_err(|_| "connector setup progress event is not valid UTF-8".to_string())?;
    parse_connector_setup_event_line(line).map(Some)
}

/// Decode one canonical `{ schemaVersion, ok, data }` event envelope.
pub fn parse_connector_setup_event_line(line: &str) -> Result<HarnConnectorSetupEvent, String> {
    if line.len() > MAX_EVENT_LINE_BYTES {
        return Err("connector setup progress event is too large".to_string());
    }
    let envelope: Value = serde_json::from_str(line)
        .map_err(|_| "connector setup progress event is not valid JSON".to_string())?;
    let object = envelope
        .as_object()
        .ok_or_else(|| "connector setup progress event must be an object".to_string())?;
    if object.get("schemaVersion").and_then(Value::as_u64) != Some(1)
        || object.get("ok").and_then(Value::as_bool) != Some(true)
    {
        return Err("connector setup progress event has an invalid envelope".to_string());
    }
    let data = object
        .get("data")
        .filter(|value| value.is_object())
        .cloned()
        .ok_or_else(|| "connector setup progress event did not include data".to_string())?;
    let event: HarnConnectorSetupEvent = serde_json::from_value(data.clone())
        .map_err(|_| "connector setup progress event has an invalid typed payload".to_string())?;
    validate_event_shape(&data, &event)?;
    Ok(event)
}

fn validate_event_shape(data: &Value, event: &HarnConnectorSetupEvent) -> Result<(), String> {
    const FIELDS: &[&str] = &[
        "schema",
        "sequence",
        "connector",
        "stage",
        "status",
        "interaction",
        "message",
        "error_code",
        "recovery",
    ];
    let object = data
        .as_object()
        .ok_or_else(|| "connector setup progress payload must be an object".to_string())?;
    if object.keys().any(|key| !FIELDS.contains(&key.as_str())) {
        return Err("connector setup progress payload has unknown fields".to_string());
    }
    if event.schema != EVENT_SCHEMA {
        return Err("connector setup progress event has an unsupported schema".to_string());
    }
    if event.sequence == 0 || !valid_connector_id(&event.connector) {
        return Err("connector setup progress event has an invalid identity".to_string());
    }
    validate_copy("message", &event.message)?;
    if let Some(recovery) = &event.recovery {
        validate_copy("recovery", recovery)?;
    }

    let terminal_failure = matches!(
        event.status,
        HarnConnectorSetupStatus::Failed
            | HarnConnectorSetupStatus::Cancelled
            | HarnConnectorSetupStatus::TimedOut
    );
    if terminal_failure != event.error_code.is_some()
        || terminal_failure != event.recovery.is_some()
    {
        return Err(
            "connector setup terminal failure must include an error code and recovery".to_string(),
        );
    }
    if event.status == HarnConnectorSetupStatus::Succeeded
        && event.stage != HarnConnectorSetupStage::Ready
    {
        return Err("connector setup success must use the ready stage".to_string());
    }
    if event.status == HarnConnectorSetupStatus::InProgress
        && event.stage == HarnConnectorSetupStage::Ready
    {
        return Err("connector setup ready stage must be terminal".to_string());
    }
    Ok(())
}

fn valid_connector_id(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 128
        && value.bytes().all(|byte| {
            byte.is_ascii_lowercase() || byte.is_ascii_digit() || matches!(byte, b'_' | b'-' | b'.')
        })
}

fn validate_copy(label: &str, value: &str) -> Result<(), String> {
    if value.trim().is_empty()
        || value.len() > MAX_PRODUCT_COPY_BYTES
        || value.chars().any(char::is_control)
    {
        return Err(format!(
            "connector setup progress event has invalid {label} copy"
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::io::Cursor;

    use serde_json::json;

    use super::*;
    use crate::{HarnConnectorSetupInteraction, HarnConnectorSetupStatus};

    fn envelope(data: Value) -> String {
        serde_json::to_string(&json!({
            "schemaVersion": 1,
            "ok": true,
            "data": data,
            "error": null,
            "warnings": []
        }))
        .unwrap()
    }

    #[test]
    fn generated_event_enums_own_the_closed_wire_values() {
        let event = parse_connector_setup_event_line(&envelope(json!({
            "schema": EVENT_SCHEMA,
            "sequence": 4,
            "connector": "google_workspace",
            "stage": "waiting_for_user",
            "status": "in_progress",
            "interaction": "browser",
            "message": "Finish sign-in in your browser."
        })))
        .unwrap();
        assert_eq!(event.status, HarnConnectorSetupStatus::InProgress);
        assert_eq!(event.interaction, HarnConnectorSetupInteraction::Browser);
    }

    #[test]
    fn validation_rejects_unknown_fields_unsafe_copy_and_incoherent_terminal_state() {
        for data in [
            json!({
                "schema": EVENT_SCHEMA,
                "sequence": 1,
                "connector": "google_workspace",
                "stage": "waiting_for_user",
                "status": "in_progress",
                "interaction": "browser",
                "message": "Working.",
                "provider_payload": "must not cross"
            }),
            json!({
                "schema": EVENT_SCHEMA,
                "sequence": 1,
                "connector": "google_workspace",
                "stage": "waiting_for_user",
                "status": "in_progress",
                "interaction": "browser",
                "message": "unsafe\ncopy"
            }),
            json!({
                "schema": EVENT_SCHEMA,
                "sequence": 1,
                "connector": "google_workspace",
                "stage": "exchanging",
                "status": "failed",
                "interaction": "none",
                "message": "Sign-in failed."
            }),
        ] {
            assert!(parse_connector_setup_event_line(&envelope(data)).is_err());
        }
    }

    #[test]
    fn bounded_reader_discards_an_oversized_line_and_resumes() {
        let valid = envelope(json!({
            "schema": EVENT_SCHEMA,
            "sequence": 2,
            "connector": "google_workspace",
            "stage": "ready",
            "status": "succeeded",
            "interaction": "none",
            "message": "The service is connected."
        }));
        let input = format!(
            "{{\"padding\":\"{}\"}}\n{valid}\n",
            "x".repeat(MAX_EVENT_LINE_BYTES)
        );
        let mut reader = Cursor::new(input);
        assert!(read_connector_setup_event(&mut reader).is_err());
        assert_eq!(
            read_connector_setup_event(&mut reader)
                .unwrap()
                .unwrap()
                .status,
            HarnConnectorSetupStatus::Succeeded
        );
    }
}
