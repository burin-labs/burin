//! Behavioural tests for the attach client.

use super::http::{items, DEFAULT_PROTOCOL_VERSION};
use super::target::{resolve_attach_base_url, DiscoveryFile};
use super::*;

#[test]
fn attach_task_value_may_look_like_a_flag() {
    let task = parse_attach_options(&["--task".into(), "--json".into()]).unwrap();
    assert_eq!(task.task.as_deref(), Some("--json"));
    assert!(!task.json);
}

#[test]
fn attach_options_positional_url_and_task() {
    let opts = parse_attach_options(&[
        "http://127.0.0.1:8787".into(),
        "--task".into(),
        "do a thing".into(),
        "--wait".into(),
        "--timeout-ms".into(),
        "5000".into(),
    ])
    .expect("parse");
    assert_eq!(opts.base_url.as_deref(), Some("http://127.0.0.1:8787"));
    assert_eq!(opts.task.as_deref(), Some("do a thing"));
    assert!(opts.wait);
    assert_eq!(opts.timeout_ms, 5000);
}

#[test]
fn attach_url_flag_and_equals_form() {
    let opts =
        parse_attach_options(&["--url=http://x:1".into(), "--api-key=tok".into()]).expect("parse");
    assert_eq!(opts.base_url.as_deref(), Some("http://x:1"));
    assert_eq!(opts.api_key.as_deref(), Some("tok"));
}

#[test]
fn attach_rejects_acp_websocket_discovery_url() {
    let temp = tempfile::tempdir().expect("tempdir");
    let burin_dir = temp.path().join(".burin");
    std::fs::create_dir(&burin_dir).expect("create .burin");
    std::fs::write(
        burin_dir.join("local-agent-server.json"),
        json!({ "base_url": "ws://127.0.0.1:8789/acp" }).to_string(),
    )
    .expect("write discovery");

    let err = resolve_attach_base_url(None, temp.path().to_str().expect("utf8 path"))
        .expect_err("usage error");

    assert!(err
        .to_string()
        .contains("use `burin --acp-url <url>` for ACP WebSocket endpoints"));
}

#[test]
fn attach_timeout_must_be_positive() {
    let err = parse_attach_options(&["--timeout-ms".into(), "0".into()]).expect_err("usage");
    assert!(err.to_string().contains("[usage]"));
}

#[test]
fn wait_timeout_detection() {
    let submission = json!({ "waited": true, "completed": false });
    assert!(wait_timed_out(Some(&submission)));
    let done = json!({ "waited": true, "completed": true });
    assert!(!wait_timed_out(Some(&done)));
    assert!(!wait_timed_out(None));
}

#[test]
fn control_capabilities_map_from_ids() {
    let caps = vec![
        json!({ "id": "tasks" }),
        json!({ "id": "permissions" }),
        json!({ "id": "workflow_trigger_runs" }),
    ];
    let controls = control_capabilities(&caps);
    assert!(controls.contains(&"prompt".to_string()));
    assert!(controls.contains(&"permission_response".to_string()));
    assert!(controls.contains(&"workflow_trigger_runs".to_string()));
    assert!(!controls.contains(&"workspace_files".to_string()));
}

#[test]
fn advertised_live_attach_is_preferred() {
    let discovery = json!({
        "live_attach": {
            "available": true,
            "transport": "acp-websocket",
            "acp_url": "wss://x/acp",
            "events_url": "https://x/events",
            "sessions_url": "https://x/sessions",
            "controls_url": "https://x/v1",
            "control_capabilities": ["prompt"],
            "auth_required": true,
        }
    });
    let live = live_attach_metadata("http://x", &discovery, &[], true);
    assert_eq!(live["transport"], json!("acp-websocket"));
    assert_eq!(live["acp_url"], json!("wss://x/acp"));
    assert_eq!(live["auth_required"], json!(true));
}

#[test]
fn advertised_acp_websocket_allows_rest_urls_to_be_absent() {
    let discovery = json!({
        "live_attach": {
            "available": true,
            "transport": "acp-websocket",
            "acp_url": "ws://127.0.0.1:8789/acp",
            "events_url": Value::Null,
            "sessions_url": Value::Null,
            "controls_url": Value::Null,
            "control_capabilities": ["session_load"],
            "auth_required": false,
        }
    });
    let live = live_attach_metadata("http://x", &discovery, &[], false);
    assert_eq!(live["transport"], json!("acp-websocket"));
    assert_eq!(live["acp_url"], json!("ws://127.0.0.1:8789/acp"));
    assert_eq!(live["events_url"], Value::Null);
    assert_eq!(live["control_capabilities"], json!(["session_load"]));
}

#[test]
fn advertised_sse_requires_rest_urls() {
    let discovery = json!({
        "live_attach": {
            "available": true,
            "transport": "harn-agents-api-sse",
            "events_url": Value::Null,
            "sessions_url": "http://advertised/v1/sessions",
            "controls_url": "http://advertised/v1",
            "control_capabilities": ["permission_response"],
        },
    });
    let live = live_attach_metadata(
        "http://fallback",
        &discovery,
        &[json!({ "id": "tasks" })],
        false,
    );
    assert_eq!(live["transport"], json!("harn-agents-api-sse"));
    assert_eq!(
        live["events_url"],
        json!("http://fallback/v1/events/stream")
    );
    assert_eq!(live["control_capabilities"], json!(["prompt", "cancel"]));
}

#[test]
fn live_attach_falls_back_to_sse() {
    let discovery = json!({ "resources": {} });
    let live = live_attach_metadata("http://x:1", &discovery, &[], false);
    assert_eq!(live["transport"], json!("harn-agents-api-sse"));
    assert_eq!(live["events_url"], json!("http://x:1/v1/events/stream"));
    assert_eq!(live["sessions_url"], json!("http://x:1/v1/sessions"));
    assert_eq!(
        live["workflow_trigger_runs_url"],
        json!("http://x:1/v1/workflow-trigger-runs")
    );
}

#[test]
fn summary_renders_counts_and_task() {
    let outcome = AttachOutcome {
        summary: json!({
            "base_url": "http://x:1",
            "openapi_url": "http://x:1/openapi.json",
            "health": { "status": "ready", "version": "0.8.70" },
            "protocol_version": DEFAULT_PROTOCOL_VERSION,
            "counts": {
                "sessions": 1,
                "events": 2,
                "workflow_trigger_runs": 6,
                "permission_requests": 3,
                "tools": 4,
                "capabilities": 5,
            },
            "live_attach": {
                "transport": "harn-agents-api-sse",
                "events_url": "http://x:1/v1/events/stream",
            },
        }),
        submission: Some(json!({
            "task": { "id": "task-1", "status": "RUNNING" },
            "task_events": [{ "id": "evt-1" }],
        })),
    };
    let rendered = format_attach_summary(&outcome);
    assert!(rendered.contains("Attached to http://x:1"));
    assert!(rendered.contains("Sessions: 1"));
    assert!(rendered.contains("Workflow trigger runs: 6"));
    assert!(rendered.contains("Submitted task: task-1"));
}

#[test]
fn typed_response_envelopes_decode_and_default() {
    // Discovery file: base_url decodes; extra keys tolerated.
    let discovery: DiscoveryFile =
        serde_json::from_str(r#"{ "base_url": "http://x:1", "extra": true }"#).expect("decode");
    assert_eq!(discovery.base_url.as_deref(), Some("http://x:1"));

    // A list is read out of `data`; missing or non-array -> empty.
    let local = items(&json!({ "data": [{ "id": "a" }, { "id": "b" }] }));
    assert_eq!(local.len(), 2);
    assert_eq!(local[0]["id"], json!("a"));
    assert!(items(&json!({})).is_empty());
    assert!(items(&json!({ "data": "not a list" })).is_empty());

    // Capabilities envelope: items stay Value; missing -> empty.
    let caps: CapabilitiesEnvelope =
        serde_json::from_value(json!({ "capabilities": [{ "id": "tasks" }] })).expect("decode");
    assert_eq!(caps.capabilities.len(), 1);
    assert_eq!(caps.capabilities[0]["id"], json!("tasks"));
}

#[test]
fn path_part_encodes_reserved() {
    assert_eq!(path_part("abc-123_X.y"), "abc-123_X.y");
    assert_eq!(path_part("a/b"), "a%2Fb");
    assert_eq!(path_part("a b"), "a%20b");
}

/// A server that records the request line of everything it is sent and
/// answers 404 to all of it. It exists to observe *order*, so it deliberately
/// never succeeds: whatever the client asks for first is the only thing this
/// fixture can report.
struct RecordingServer {
    base_url: String,
    requests: std::sync::Arc<std::sync::Mutex<Vec<String>>>,
    handle: Option<std::thread::JoinHandle<()>>,
}

impl RecordingServer {
    fn start() -> Self {
        use std::io::{BufRead, BufReader, Write};

        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind recording server");
        let base_url = format!("http://{}", listener.local_addr().expect("addr"));
        let requests = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let recorder = std::sync::Arc::clone(&requests);
        let handle = std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(mut stream) = stream else { break };
                let mut reader = BufReader::new(stream.try_clone().expect("clone stream"));
                let mut request_line = String::new();
                if reader.read_line(&mut request_line).is_err() {
                    break;
                }
                if request_line.is_empty() {
                    break;
                }
                recorder
                    .lock()
                    .expect("record request")
                    .push(request_line.trim().to_string());
                let _ = stream.write_all(
                    b"HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\nconnection: close\r\n\r\n",
                );
                let _ = stream.flush();
            }
        });
        Self {
            base_url,
            requests,
            handle: Some(handle),
        }
    }

    fn recorded(&self) -> Vec<String> {
        self.requests.lock().expect("read requests").clone()
    }
}

impl Drop for RecordingServer {
    fn drop(&mut self) {
        // Dropping the listener thread's handle is enough: the test holds no
        // keep-alive connections, so the accept loop ends with the process.
        self.handle.take();
    }
}

/// Nothing may be created before the server has answered as an Agents API
/// server.
///
/// `submit_task` creates a workspace, a session, and a task. Before the
/// handshake existed, `--task` sent `GET /v1/workspaces?limit=100` first and
/// would have gone on to POST against whatever answered — measured against a
/// live non-Agents-API host, which returned 401 there rather than at the
/// discovery document. This asserts the first request the server ever sees.
#[test]
fn attach_handshakes_before_it_submits_anything() {
    let server = RecordingServer::start();
    let temp = tempfile::tempdir().expect("tempdir");
    let options = AttachOptions {
        base_url: Some(server.base_url.clone()),
        task: Some("create nothing".into()),
        ..AttachOptions::default()
    };

    let error = run_attach(&options, temp.path().to_str().expect("utf8 path"))
        .expect_err("a 404 server cannot be attached to");

    let recorded = server.recorded();
    assert_eq!(
        recorded.first().map(String::as_str),
        Some("GET /v1 HTTP/1.1"),
        "the handshake must be the first request; saw {recorded:?}",
    );
    assert!(
        !recorded.iter().any(|line| line.starts_with("POST ")),
        "no resource may be created before the handshake succeeds; saw {recorded:?}",
    );
    assert!(
        !recorded.iter().any(|line| line.contains("/v1/workspaces")),
        "the workspace lookup belongs after the handshake; saw {recorded:?}",
    );
    let message = error.to_string();
    assert!(
        message.contains("did not answer as a local Harn Agents API server"),
        "the error must name the category, not just a status: {message}",
    );
    assert!(
        message.contains("Nothing was submitted"),
        "the error must tell the caller no task was sent: {message}",
    );
}
