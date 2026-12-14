//! ACP frame tracing, and the secret redaction it must never skip.
//!
//! A trace writes request/response frames to disk, so every value that could
//! be a credential is redacted before it lands there. That is the whole reason
//! this module is separable and worth reading on its own.
//!
//! Split out of the former 2563-line `engine/src/lib.rs`.

use super::*;
use std::collections::HashSet;
use std::sync::Mutex;

/// Enables redacted bidirectional JSONL ACP wire tracing at the engine
/// transport boundary.
pub const BURIN_TUI_ACP_TRACE_ENV: &str = "BURIN_TUI_ACP_TRACE";
#[derive(Clone)]
pub(crate) struct AcpTrace {
    sink: Arc<dyn Fn(Value) + Send + Sync + 'static>,
    private_requests: Arc<Mutex<HashSet<(&'static str, String)>>>,
}

impl AcpTrace {
    pub(crate) fn from_process_env() -> Option<Self> {
        let raw = std::env::var(BURIN_TUI_ACP_TRACE_ENV).ok()?;
        if !env_flag_enabled(&raw) {
            return None;
        }
        Some(Self::stderr())
    }

    pub(crate) fn stderr() -> Self {
        Self::with_sink(|event| eprintln!("{event}"))
    }

    pub(crate) fn with_sink(sink: impl Fn(Value) + Send + Sync + 'static) -> Self {
        Self {
            sink: Arc::new(sink),
            private_requests: Arc::new(Mutex::new(HashSet::new())),
        }
    }

    pub(crate) fn record_outbound(&self, frame: &Value) {
        self.record_json_frame("outbound", frame);
    }

    pub(crate) fn record_inbound_raw(&self, raw: &str) {
        match serde_json::from_str::<Value>(raw) {
            Ok(frame) => self.record_json_frame("inbound", &frame),
            Err(_) => self.record_json_frame("inbound", &json!({ "raw": raw })),
        }
    }

    pub(crate) fn record_json_frame(&self, direction: &'static str, frame: &Value) {
        let mut event = Map::new();
        event.insert("ts_ms".to_string(), json!(current_timestamp_ms()));
        event.insert("direction".to_string(), json!(direction));
        event.insert("kind".to_string(), json!(acp_frame_kind(frame)));
        if let Some(method) = frame.get("method").and_then(Value::as_str) {
            event.insert("method".to_string(), json!(method));
        }
        if let Some(id) = frame.get("id") {
            event.insert("id".to_string(), id.clone());
        }
        let private_request = frame.get("method").and_then(Value::as_str)
            == Some(burin_tui_protocol::method::SESSION_INPUTS);
        let private_response = {
            let mut requests = self
                .private_requests
                .lock()
                .unwrap_or_else(|p| p.into_inner());
            if private_request {
                if let Some(id) = frame.get("id") {
                    requests.insert((direction, id.to_string()));
                }
            }
            let origin = if direction == "inbound" {
                "outbound"
            } else {
                "inbound"
            };
            // Keep IDs for this connection: late and duplicate replies are private too.
            frame.get("method").is_none()
                && frame
                    .get("id")
                    .is_some_and(|id| requests.contains(&(origin, id.to_string())))
        };
        let safe_frame = if private_request {
            json!({"method":burin_tui_protocol::method::SESSION_INPUTS, "params":"[private input transfer]"})
        } else if private_response {
            json!({"private_input_response":"[private input transfer]"})
        } else {
            redact_value(frame.clone())
        };
        event.insert("frame".to_string(), safe_frame);
        (self.sink)(Value::Object(event));
    }
}

pub(crate) fn env_flag_enabled(raw: &str) -> bool {
    let normalized = raw.trim().to_ascii_lowercase();
    matches!(normalized.as_str(), "1" | "true" | "yes" | "on")
}

pub(crate) fn current_timestamp_ms() -> u64 {
    let millis = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis();
    millis.try_into().unwrap_or(u64::MAX)
}

pub(crate) fn acp_frame_kind(frame: &Value) -> &'static str {
    if frame.get("method").is_some() && frame.get("id").is_some() {
        "request"
    } else if frame.get("method").is_some() {
        "notification"
    } else if frame.get("error").is_some() {
        "error"
    } else if frame.get("result").is_some() {
        "response"
    } else {
        "frame"
    }
}

pub(crate) fn redact_value(value: Value) -> Value {
    match value {
        Value::Object(object) => Value::Object(redact_object(object)),
        Value::Array(values) => Value::Array(values.into_iter().map(redact_value).collect()),
        Value::String(text) if looks_like_secret_string(&text) => {
            Value::String("[redacted]".to_string())
        }
        other => other,
    }
}

pub(crate) fn redact_object(object: Map<String, Value>) -> Map<String, Value> {
    object
        .into_iter()
        .map(|(key, value)| {
            let redacted = if is_secret_like_key(&key) {
                Value::String("[redacted]".to_string())
            } else {
                redact_value(value)
            };
            (key, redacted)
        })
        .collect()
}

pub(crate) fn is_secret_like_key(key: &str) -> bool {
    let lower = key.to_ascii_lowercase();
    let compact: String = lower
        .chars()
        .filter(|ch| *ch != '_' && *ch != '-')
        .collect();
    compact == "token"
        || compact.ends_with("token")
        || compact == "protectedvalues"
        || compact == "apikey"
        || compact.ends_with("apikey")
        || compact == "authorization"
        || compact == "clientsecret"
        || compact == "accesstoken"
        || compact == "refreshtoken"
        || compact.contains("password")
        || compact.contains("credential")
        || compact.contains("secret")
}

pub(crate) fn looks_like_bearer_secret(value: &str) -> bool {
    let trimmed = value.trim_start();
    trimmed
        .get(..7)
        .is_some_and(|prefix| prefix.eq_ignore_ascii_case("bearer "))
        || contains_embedded_bearer_secret(value)
}

pub(crate) fn looks_like_secret_string(value: &str) -> bool {
    looks_like_bearer_secret(value)
        || contains_secret_token(value)
        || contains_secret_assignment(value)
}

pub(crate) fn contains_embedded_bearer_secret(value: &str) -> bool {
    let lower = value.to_ascii_lowercase();
    for (index, _) in lower.match_indices("bearer ") {
        let token_start = index + "bearer ".len();
        let token = lower[token_start..]
            .chars()
            .take_while(|ch| is_secret_token_char(*ch))
            .collect::<String>();
        if token.len() >= 8 {
            return true;
        }
    }
    false
}

pub(crate) fn contains_secret_token(value: &str) -> bool {
    burin_tui_util::secret_redaction::contains_secret_token(value)
}

pub(crate) fn contains_secret_assignment(value: &str) -> bool {
    value.lines().any(line_contains_secret_assignment)
}

pub(crate) fn line_contains_secret_assignment(line: &str) -> bool {
    let lower = line.to_ascii_lowercase();
    for marker in [
        "api_key",
        "api-key",
        "apikey",
        "authorization",
        "token",
        "password",
        "secret",
        "credential",
    ] {
        for (index, _) in lower.match_indices(marker) {
            let authorization_marker = marker == "authorization";
            if has_secret_assignment_value(&line[index + marker.len()..], authorization_marker) {
                return true;
            }
        }
    }
    false
}

pub(crate) fn has_secret_assignment_value(remainder: &str, authorization_marker: bool) -> bool {
    let mut rest = remainder.trim_start();
    rest = rest.trim_start_matches(['"', '\'']);
    rest = rest.trim_start();
    let Some(delimiter) = rest.chars().next() else {
        return false;
    };
    if delimiter != '=' && delimiter != ':' {
        return false;
    }
    rest = &rest[delimiter.len_utf8()..];
    rest = rest.trim_start();
    rest = rest.trim_start_matches(['"', '\'']);
    if authorization_marker {
        rest = strip_authorization_scheme(rest).unwrap_or(rest);
    }
    rest.chars()
        .take_while(|ch| {
            !ch.is_ascii_whitespace() && !matches!(*ch, '"' | '\'' | ',' | ';' | '}' | ']')
        })
        .count()
        >= 8
}

pub(crate) fn strip_authorization_scheme(value: &str) -> Option<&str> {
    for scheme in ["bearer", "basic", "token"] {
        let prefix = value.get(..scheme.len())?;
        if prefix.eq_ignore_ascii_case(scheme) {
            let after = &value[scheme.len()..];
            if after
                .chars()
                .next()
                .is_some_and(|ch| ch.is_ascii_whitespace())
            {
                return Some(after.trim_start());
            }
        }
    }
    None
}

pub(crate) fn is_secret_token_char(ch: char) -> bool {
    ch.is_ascii_alphanumeric() || ch == '-' || ch == '_'
}

pub(crate) fn traced_response_channel(
    trace: Option<AcpTrace>,
) -> (
    UnboundedSender<String>,
    UnboundedReceiver<String>,
    Option<std::thread::JoinHandle<()>>,
) {
    let (engine_response_tx, mut engine_response_rx) = mpsc::unbounded_channel::<String>();
    let Some(trace) = trace else {
        return (engine_response_tx, engine_response_rx, None);
    };
    let (client_response_tx, client_response_rx) = mpsc::unbounded_channel::<String>();
    let thread = std::thread::Builder::new()
        .name("burin-tui-acp-trace".to_string())
        .spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .expect("build current-thread runtime for ACP trace forwarder");
            runtime.block_on(async move {
                while let Some(raw) = engine_response_rx.recv().await {
                    trace.record_inbound_raw(&raw);
                    if client_response_tx.send(raw).is_err() {
                        break;
                    }
                }
            });
        })
        .expect("spawn ACP trace forwarder thread");
    (engine_response_tx, client_response_rx, Some(thread))
}

// The trace-writing path is exercised end to end in `transport`, where the
// `ChannelTransport` these assertions build actually lives; keeping the tests
// there avoids widening its fields purely to relocate a test.
