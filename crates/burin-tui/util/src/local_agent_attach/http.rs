//! Agents API transport: one request shape, one error shape, one place that
//! decides what a failing response tells the reader.
//!
//! Every call the attach client makes goes through here, so the protocol header
//! and the bearer credential are attached in one place and a non-success status
//! reports its body the same way whichever verb produced it.

use anyhow::{anyhow, Context, Result};
use serde::Deserialize;
use serde_json::Value;

pub(super) const DEFAULT_PROTOCOL_VERSION: &str = burin_tui_protocol::AGENTS_PROTOCOL_VERSION;
pub(super) const REQUEST_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(15);

/// How much of a failing response body is quoted back to the caller.
const ERROR_BODY_SNIPPET: usize = 200;

/// Typed envelope for `GET /v1/capabilities` (`{ "capabilities": [...] }`).
/// Items are passed on to `control_capabilities`/`live_attach_metadata` (which
/// take `&[Value]`) and re-emitted, so they stay `Value`; only the envelope is
/// typed.
#[derive(Debug, Clone, Default, Deserialize)]
pub(super) struct CapabilitiesEnvelope {
    #[serde(default)]
    pub(super) capabilities: Vec<Value>,
}

pub(super) fn protocol_headers(
    builder: reqwest::blocking::RequestBuilder,
    api_key: Option<&str>,
) -> reqwest::blocking::RequestBuilder {
    let builder = builder.header("Harn-Agents-Protocol-Version", DEFAULT_PROTOCOL_VERSION);
    match api_key {
        Some(key) => builder.header("Authorization", format!("Bearer {key}")),
        None => builder,
    }
}

pub(super) fn get_json(
    client: &reqwest::blocking::Client,
    url: &str,
    api_key: Option<&str>,
) -> Result<Value> {
    let response = protocol_headers(client.get(url), api_key)
        .send()
        .with_context(|| format!("GET {url}"))?;
    if !response.status().is_success() {
        return Err(status_error(url, response));
    }
    response
        .json::<Value>()
        .with_context(|| format!("parse {url}"))
}

/// Reads the `data` list a local server publishes. A key that is absent or is
/// not an array yields an empty list, which is what every caller already
/// treated a missing list as.
pub(super) fn list_data(
    client: &reqwest::blocking::Client,
    base_url: &str,
    api_key: Option<&str>,
    path: &str,
) -> Result<Vec<Value>> {
    let body = get_json(client, &format!("{base_url}{path}"), api_key)?;
    Ok(items(&body))
}

pub(super) fn items(body: &Value) -> Vec<Value> {
    body.get("data")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default()
}

pub(super) fn get_resource(
    client: &reqwest::blocking::Client,
    base_url: &str,
    api_key: Option<&str>,
    path: &str,
) -> Result<Value> {
    let url = format!("{base_url}{path}");
    let value = get_json(client, &url, api_key)?;
    identified(&url, value)
}

pub(super) fn create_resource(
    client: &reqwest::blocking::Client,
    base_url: &str,
    api_key: Option<&str>,
    path: &str,
    body: Value,
) -> Result<Value> {
    let url = format!("{base_url}{path}");
    let response = protocol_headers(client.post(&url), api_key)
        .header("content-type", "application/json")
        .body(body.to_string())
        .send()
        .with_context(|| format!("POST {url}"))?;
    if !response.status().is_success() {
        return Err(status_error(&url, response));
    }
    let value: Value = response.json().with_context(|| format!("parse {url}"))?;
    identified(&url, value)
}

/// The body is the diagnosis. A bare `returned HTTP 403` sends the reader to
/// the server logs, while the refusal itself already names what it wanted — a
/// missing scope, a rejected field — so it is quoted back rather than dropped.
fn status_error(url: &str, response: reqwest::blocking::Response) -> anyhow::Error {
    let status = response.status().as_u16();
    let text = response.text().unwrap_or_default();
    let snippet: String = text.chars().take(ERROR_BODY_SNIPPET).collect();
    anyhow!("{url} returned HTTP {status}: {snippet}")
}

/// Refuses a resource body that carries no id.
///
/// The error names the request. Which of the several calls a run makes came
/// back unusable is the whole diagnosis, and the body says which shape arrived.
fn identified(url: &str, value: Value) -> Result<Value> {
    if value.get("id").and_then(Value::as_str).is_none() {
        let shape: String = value.to_string().chars().take(ERROR_BODY_SNIPPET).collect();
        return Err(anyhow!("{url} answered without an id: {shape}"));
    }
    Ok(value)
}

pub(super) fn resource_url(base_url: &str, path: &str) -> String {
    if path.starts_with("http://") || path.starts_with("https://") {
        return normalize_base_url(path);
    }
    if let Some(stripped) = path.strip_prefix('/') {
        format!("{base_url}/{stripped}")
    } else {
        format!("{base_url}/{path}")
    }
}

pub(super) fn normalize_base_url(raw: &str) -> String {
    raw.trim_end_matches('/').to_string()
}

pub(super) fn string_field(value: &Value, key: &str) -> Result<String> {
    value
        .get(key)
        .and_then(Value::as_str)
        .map(str::to_string)
        .ok_or_else(|| anyhow!("Agents API response did not include {key}"))
}

pub(super) fn path_part(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for byte in value.bytes() {
        match byte {
            b'A'..=b'Z'
            | b'a'..=b'z'
            | b'0'..=b'9'
            | b'-'
            | b'_'
            | b'.'
            | b'!'
            | b'~'
            | b'*'
            | b'\''
            | b'('
            | b')' => out.push(byte as char),
            other => out.push_str(&format!("%{other:02X}")),
        }
    }
    out
}

pub(super) fn str_field<'a>(value: &'a Value, key: &str) -> &'a str {
    value.get(key).and_then(Value::as_str).unwrap_or("")
}
