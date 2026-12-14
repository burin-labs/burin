//! The one client for a `burin headless agent --control-socket` endpoint.
//!
//! The endpoint (`burin_tui_headless::control_socket`) speaks JSON-RPC, one
//! frame per line. Two callers reach it: `burin headless session
//! <status|stop|steer> --control-socket`, and the [`crate::workers`] pool
//! that supervises worker runs. Both send the same frames through this module
//! so neither can drift from the other on framing or error handling.
//!
//! A short-lived connection per call is deliberate: a controller is an outside
//! process that may be a shell loop, and a persistent attach would make a
//! controller crash look to the run like a closed endpoint.

use std::path::Path;
use std::time::Duration;

use serde_json::{json, Value};

/// Send one request and return its `result`, or the run's refusal as `Err`.
pub fn call(
    socket: &Path,
    timeout: Duration,
    method_name: &str,
    params: Value,
) -> Result<Value, String> {
    send_frame(
        socket,
        timeout,
        &json!({"jsonrpc": "2.0", "id": 1, "method": method_name, "params": params}),
        method_name,
    )
}

/// Answer a forwarded approval ask: a JSON-RPC response whose `id` is the
/// ask's `requestId`. `allow` runs that one call once; anything else refuses.
pub fn answer_ask(
    socket: &Path,
    timeout: Duration,
    request_id: &str,
    allow: bool,
) -> Result<Value, String> {
    let outcome = if allow { "allow" } else { "deny" };
    send_frame(
        socket,
        timeout,
        &json!({"jsonrpc": "2.0", "id": request_id, "result": {"outcome": outcome}}),
        "ask answer",
    )
}

#[cfg(unix)]
fn send_frame(
    socket: &Path,
    timeout: Duration,
    frame: &Value,
    label: &str,
) -> Result<Value, String> {
    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::net::UnixStream;

    let shown = socket.display();
    let mut stream = UnixStream::connect(socket)
        .map_err(|error| format!("connect run control socket {shown}: {error}"))?;
    stream.set_read_timeout(Some(timeout)).ok();
    stream.set_write_timeout(Some(timeout)).ok();
    let mut request = frame.to_string();
    request.push('\n');
    stream
        .write_all(request.as_bytes())
        .map_err(|error| format!("send {label} to {shown}: {error}"))?;
    stream.flush().ok();
    let mut line = String::new();
    BufReader::new(&stream)
        .read_line(&mut line)
        .map_err(|error| format!("read the run's answer to {label}: {error}"))?;
    if line.trim().is_empty() {
        return Err(format!(
            "the run closed the control socket without answering {label}"
        ));
    }
    let response: Value = serde_json::from_str(line.trim())
        .map_err(|error| format!("decode the run's answer to {label}: {error}"))?;
    if let Some(error) = response.get("error") {
        return Err(format!(
            "the run refused {label}: {}",
            error
                .get("message")
                .and_then(Value::as_str)
                .unwrap_or("no message")
        ));
    }
    response
        .get("result")
        .cloned()
        .ok_or_else(|| format!("the run's answer to {label} had neither result nor error"))
}

#[cfg(not(unix))]
fn send_frame(
    socket: &Path,
    _timeout: Duration,
    _frame: &Value,
    _label: &str,
) -> Result<Value, String> {
    Err(format!(
        "a run control socket needs a Unix platform; {} cannot be reached here",
        socket.display()
    ))
}
