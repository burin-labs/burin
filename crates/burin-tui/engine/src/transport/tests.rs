mod private_input_trace;

use super::*;
use crate::test_support::SANDBOX_ENV_LOCK;
use harn_serve::AcpChannelHandle;

use std::rc::Rc;
use std::sync::{Arc, Mutex};
use tokio_tungstenite::tungstenite::handshake::server::{
    Callback, ErrorResponse, Request, Response,
};

struct AuthCaptureCallback {
    auth_header: Arc<Mutex<Option<String>>>,
}

impl Callback for AuthCaptureCallback {
    // Tungstenite's callback trait fixes `ErrorResponse` by value.
    #[allow(clippy::result_large_err)]
    fn on_request(self, request: &Request, response: Response) -> Result<Response, ErrorResponse> {
        let auth = request
            .headers()
            .get("authorization")
            .and_then(|value| value.to_str().ok())
            .map(str::to_string);
        *self.auth_header.lock().expect("auth mutex") = auth;
        Ok(response)
    }
}

#[test]
fn tui_event_sink_policy_suppresses_harn_info_logs_by_default() {
    let env_lock_guard = SANDBOX_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let previous_debug = std::env::var_os(BURIN_TUI_DEBUG_ENV);
    let previous_trace = std::env::var_os(BURIN_TUI_ACP_TRACE_ENV);
    std::env::remove_var(BURIN_TUI_DEBUG_ENV);
    std::env::remove_var(BURIN_TUI_ACP_TRACE_ENV);

    let sink = Rc::new(harn_vm::events::CollectorSink::new());
    harn_vm::events::clear_event_sinks();
    harn_vm::events::add_event_sink(sink.clone());
    configure_harn_event_sinks(HarnLogs::Silenced);
    harn_vm::events::log_info_meta(
        "policy.nested_execution_descent",
        "nested execution descent into agent_loop: test",
        Default::default(),
    );

    assert!(
        sink.logs.borrow().is_empty(),
        "normal TUI mode must not let Harn INFO logs write into the terminal viewport"
    );

    // The IDE's stdio server keeps them: its host reads stderr and sets the level.
    harn_vm::events::add_event_sink(sink.clone());
    configure_harn_event_sinks(HarnLogs::Stderr);
    harn_vm::events::log_warn("policy", "kept for the embedding host");
    assert_eq!(sink.logs.borrow().len(), 1);

    harn_vm::events::reset_event_sinks();
    match previous_debug {
        Some(value) => std::env::set_var(BURIN_TUI_DEBUG_ENV, value),
        None => std::env::remove_var(BURIN_TUI_DEBUG_ENV),
    }
    match previous_trace {
        Some(value) => std::env::set_var(BURIN_TUI_ACP_TRACE_ENV, value),
        None => std::env::remove_var(BURIN_TUI_ACP_TRACE_ENV),
    }
    drop(env_lock_guard);
}

#[test]
fn tui_event_sink_policy_preserves_explicit_debug_logs() {
    let env_lock_guard = SANDBOX_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let previous_debug = std::env::var_os(BURIN_TUI_DEBUG_ENV);
    let previous_trace = std::env::var_os(BURIN_TUI_ACP_TRACE_ENV);
    std::env::set_var(BURIN_TUI_DEBUG_ENV, "1");
    std::env::remove_var(BURIN_TUI_ACP_TRACE_ENV);

    let sink = Rc::new(harn_vm::events::CollectorSink::new());
    harn_vm::events::clear_event_sinks();
    harn_vm::events::add_event_sink(sink.clone());
    configure_harn_event_sinks(HarnLogs::Silenced);
    harn_vm::events::log_info_meta(
        "policy.nested_execution_descent",
        "nested execution descent into agent_loop: test",
        Default::default(),
    );

    assert_eq!(sink.logs.borrow().len(), 1);

    harn_vm::events::reset_event_sinks();
    match previous_debug {
        Some(value) => std::env::set_var(BURIN_TUI_DEBUG_ENV, value),
        None => std::env::remove_var(BURIN_TUI_DEBUG_ENV),
    }
    match previous_trace {
        Some(value) => std::env::set_var(BURIN_TUI_ACP_TRACE_ENV, value),
        None => std::env::remove_var(BURIN_TUI_ACP_TRACE_ENV),
    }
    drop(env_lock_guard);
}

#[test]
fn pump_round_trips_a_host_capabilities_reply_onto_the_request_channel() {
    // The pump must answer on the *request* channel (the side harn reads
    // our requests + our host replies from). Build a transport without an
    // engine thread so we can observe what it sends.
    let (tx, mut rx) = mpsc::unbounded_channel::<Value>();
    let transport = ChannelTransport {
        request_tx: Some(tx),
        response_rx: None,
        next_id: AtomicU64::new(1),
        acp_trace: None,
        engine_thread: None,
        engine_control: None,
        response_trace_thread: None,
        startup_observation: Default::default(),
        compiler_wrapper_observation: None,
        session_policy: None,
        github_login_can_be_offered: false,
    };
    let responder = LocalHostResponder::new();
    transport
        .pump_host_request(&responder, json!(9), "host/capabilities", &json!({}))
        .expect("pump send");
    let frame = rx.try_recv().expect("a reply frame was sent");
    assert_eq!(frame["id"], json!(9));
    assert!(frame.get("method").is_none(), "reply must have no method");
    assert!(frame["result"].is_object(), "reply carries the manifest");
}

#[test]
fn shutdown_detaches_unfinished_engine_thread() {
    let (request_tx, _request_rx) = mpsc::unbounded_channel::<Value>();
    let stuck = burin_tui_util::test_gate::BlockedWork::new();
    let engine = std::sync::Arc::clone(&stuck);
    let handle = std::thread::spawn(move || {
        engine.enter_and_block();
        Ok(())
    });
    let mut transport = ChannelTransport {
        request_tx: Some(request_tx),
        response_rx: None,
        next_id: AtomicU64::new(1),
        acp_trace: None,
        engine_thread: Some(handle),
        engine_control: None,
        response_trace_thread: None,
        startup_observation: Default::default(),
        compiler_wrapper_observation: None,
        session_policy: None,
        github_login_can_be_offered: false,
    };

    stuck.await_entry();
    transport
        .shutdown_with_join_grace(Duration::from_millis(10))
        .expect("detached shutdown is not a turn failure");
    stuck.assert_unfinished("shutdown must detach an engine thread that ignored channel close");
    stuck.release();
}

#[test]
fn shutdown_signals_harn_control_before_joining() {
    let (request_tx, _request_rx) = mpsc::unbounded_channel::<Value>();
    let control = AcpChannelHandle::default();
    let observed = control.clone();
    let handle = std::thread::spawn(|| Ok(()));
    let mut transport = ChannelTransport {
        request_tx: Some(request_tx),
        response_rx: None,
        next_id: AtomicU64::new(1),
        acp_trace: None,
        engine_thread: Some(handle),
        engine_control: Some(OwnedEngineControl {
            handle: control,
            session_projection: None,
            model_children: None,
        }),
        response_trace_thread: None,
        startup_observation: Default::default(),
        compiler_wrapper_observation: None,
        session_policy: None,
        github_login_can_be_offered: false,
    };

    transport.shutdown().expect("controlled shutdown");
    assert!(
        observed.is_shutdown(),
        "shutdown must preempt Harn's local server loop instead of relying only on channel EOF"
    );
}

#[test]
fn drop_detaches_unfinished_engine_thread() {
    let (request_tx, _request_rx) = mpsc::unbounded_channel::<Value>();
    let stuck = burin_tui_util::test_gate::BlockedWork::new();
    let engine = std::sync::Arc::clone(&stuck);
    let handle = std::thread::spawn(move || {
        engine.enter_and_block();
        Ok(())
    });
    let transport = ChannelTransport {
        request_tx: Some(request_tx),
        response_rx: None,
        next_id: AtomicU64::new(1),
        acp_trace: None,
        engine_thread: Some(handle),
        engine_control: None,
        response_trace_thread: None,
        startup_observation: Default::default(),
        compiler_wrapper_observation: None,
        session_policy: None,
        github_login_can_be_offered: false,
    };

    stuck.await_entry();
    drop(transport);
    stuck.assert_unfinished(
        "Drop must not prevent the worker process from writing its harness result",
    );
    stuck.release();
}

#[test]
fn websocket_transport_sends_jsonrpc_text_and_receives_frames() {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind websocket test");
    let addr = listener.local_addr().expect("listener addr");
    listener
        .set_nonblocking(true)
        .expect("nonblocking listener");
    let captured = Arc::new(Mutex::new(Vec::<Value>::new()));
    let captured_for_thread = captured.clone();
    let auth_header = Arc::new(Mutex::new(None::<String>));
    let auth_for_thread = auth_header.clone();

    let server_thread = std::thread::spawn(move || {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .expect("test runtime");
        runtime.block_on(async move {
            let listener = tokio::net::TcpListener::from_std(listener).expect("tokio listener");
            let (stream, _) = listener.accept().await.expect("accept websocket");
            let mut socket = tokio_tungstenite::accept_hdr_async(
                stream,
                AuthCaptureCallback {
                    auth_header: auth_for_thread,
                },
            )
            .await
            .expect("accept websocket upgrade");
            let Some(Ok(Message::Text(text))) = socket.next().await else {
                panic!("expected outbound text frame");
            };
            let frame: Value = serde_json::from_str(&text).expect("json frame");
            captured_for_thread
                .lock()
                .expect("captured mutex")
                .push(frame.clone());
            let response = json!({
                "jsonrpc": "2.0",
                "id": frame["id"].clone(),
                "result": { "ok": true },
            });
            socket
                .send(Message::Text(response.to_string().into()))
                .await
                .expect("send response");
        });
    });

    let mut transport = WebSocketTransport::connect_with_config(WebSocketTransportConfig {
        url: format!("ws://{addr}"),
        api_key: Some("secret-token".to_string()),
    })
    .expect("connect websocket transport");
    let mut frames = transport.take_frames().expect("frames");
    let id = transport
        .request("initialize", json!({ "client": "burin-test" }))
        .expect("send request");
    let raw = frames.blocking_recv().expect("response frame");
    let response: Value = serde_json::from_str(&raw).expect("response json");
    assert_eq!(response["id"], json!(id));
    assert_eq!(response["result"]["ok"], json!(true));
    drop(transport);
    server_thread.join().expect("server thread");

    assert_eq!(
        auth_header.lock().expect("auth mutex").as_deref(),
        Some("Bearer secret-token")
    );
    let captured = captured.lock().expect("captured mutex");
    assert_eq!(captured[0]["method"], json!("initialize"));
    assert_eq!(captured[0]["params"]["client"], json!("burin-test"));
}

#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn await_response_uses_one_overall_deadline() {
    let local = tokio::task::LocalSet::new();
    local
        .run_until(async {
            let (request_tx, _request_rx) = mpsc::unbounded_channel::<Value>();
            let (response_tx, mut response_rx) = mpsc::unbounded_channel::<String>();
            let transport = ChannelTransport {
                request_tx: Some(request_tx),
                response_rx: None,
                next_id: AtomicU64::new(1),
                acp_trace: None,
                engine_thread: None,
                engine_control: None,
                response_trace_thread: None,
                startup_observation: Default::default(),
                compiler_wrapper_observation: None,
                session_policy: None,
                github_login_can_be_offered: false,
            };

            let wait = tokio::task::spawn_local(async move {
                let responder = LocalHostResponder::new();
                await_response(
                    &mut response_rx,
                    &transport,
                    &responder,
                    99,
                    Duration::from_secs(5),
                )
                .await
            });
            tokio::task::yield_now().await;

            tokio::time::advance(Duration::from_secs(4)).await;
            response_tx
                .send(
                    json!({
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": {},
                    })
                    .to_string(),
                )
                .expect("send unrelated notification");
            tokio::task::yield_now().await;

            tokio::time::advance(Duration::from_secs(2)).await;
            tokio::task::yield_now().await;

            assert!(
                wait.is_finished(),
                "unrelated frames must not extend the startup deadline"
            );
            let err = wait
                .await
                .expect("wait task")
                .expect_err("response wait should time out");
            assert!(
                err.to_string()
                    .contains("timed out waiting for response id=99"),
                "error: {err}"
            );
        })
        .await;
}

fn trace_capture() -> (AcpTrace, Arc<Mutex<Vec<Value>>>) {
    let events = Arc::new(Mutex::new(Vec::new()));
    let captured = Arc::clone(&events);
    let trace = AcpTrace::with_sink(move |event| {
        captured.lock().expect("trace capture lock").push(event);
    });
    (trace, events)
}

fn only_trace_event(events: &Mutex<Vec<Value>>) -> Value {
    let events = events.lock().expect("trace capture lock");
    assert_eq!(events.len(), 1, "trace events: {events:#?}");
    events[0].clone()
}

#[test]
fn acp_trace_records_outbound_requests_with_redaction() {
    let (trace, events) = trace_capture();
    let (tx, mut rx) = mpsc::unbounded_channel::<Value>();
    let transport = ChannelTransport {
        request_tx: Some(tx),
        response_rx: None,
        next_id: AtomicU64::new(1),
        acp_trace: Some(trace),
        engine_thread: None,
        engine_control: None,
        response_trace_thread: None,
        startup_observation: Default::default(),
        compiler_wrapper_observation: None,
        session_policy: None,
        github_login_can_be_offered: false,
    };

    let request_id = transport
        .request(
            "session/new",
            json!({
                "api_key": "secret",
                "nested": { "password": "hunter2" },
                "safe": "visible",
            }),
        )
        .expect("send request");

    assert_eq!(request_id, 1);
    let sent = rx.try_recv().expect("request frame");
    assert_eq!(sent["method"], json!("session/new"));

    let event = only_trace_event(&events);
    assert_eq!(event["direction"], json!("outbound"));
    assert_eq!(event["kind"], json!("request"));
    assert_eq!(event["method"], json!("session/new"));
    assert_eq!(event["id"], json!(1));
    assert!(event["ts_ms"].as_u64().expect("numeric timestamp") > 0);
    assert_eq!(event["frame"]["params"]["api_key"], json!("[redacted]"));
    assert_eq!(
        event["frame"]["params"]["nested"]["password"],
        json!("[redacted]")
    );
    assert_eq!(event["frame"]["params"]["safe"], json!("visible"));
}

#[test]
fn acp_trace_structurally_excludes_protected_profile_values() {
    let (trace, events) = trace_capture();
    let (tx, mut rx) = mpsc::unbounded_channel::<Value>();
    let transport = ChannelTransport {
        request_tx: Some(tx),
        response_rx: None,
        next_id: AtomicU64::new(1),
        acp_trace: Some(trace),
        engine_thread: None,
        engine_control: None,
        response_trace_thread: None,
        startup_observation: Default::default(),
        compiler_wrapper_observation: None,
        session_policy: None,
        github_login_can_be_offered: false,
    };

    let sentinel = "profile-value-must-never-reach-a-trace";
    transport
        .request(
            "host/call",
            json!({
                "operation": "protected_profile.disclose",
                "protected_values": {
                    "legal_identity": { "given_name": sentinel },
                    "travel_documents": [{ "number": sentinel }],
                },
                "metadata": { "field_classes": ["legal_identity", "travel_documents"] },
            }),
        )
        .expect("send protected disclosure");
    let _sent = rx.try_recv().expect("request frame");

    let event = only_trace_event(&events);
    assert_eq!(
        event["frame"]["params"]["protected_values"],
        json!("[redacted]")
    );
    assert!(
        !event.to_string().contains(sentinel),
        "protected values must be structurally absent from trace output"
    );
    assert_eq!(
        event["frame"]["params"]["metadata"]["field_classes"],
        json!(["legal_identity", "travel_documents"])
    );
}

#[test]
fn acp_trace_redacts_secret_shaped_string_values() {
    let (trace, events) = trace_capture();
    let (tx, mut rx) = mpsc::unbounded_channel::<Value>();
    let transport = ChannelTransport {
        request_tx: Some(tx),
        response_rx: None,
        next_id: AtomicU64::new(1),
        acp_trace: Some(trace),
        engine_thread: None,
        engine_control: None,
        response_trace_thread: None,
        startup_observation: Default::default(),
        compiler_wrapper_observation: None,
        session_policy: None,
        github_login_can_be_offered: false,
    };

    let openrouter_key = "sk-or-abcdefghijklmnop";
    let github_token = "ghs_abcdefghijklmnopqrstuvwxyz0123456789";
    let npm_token = "npm_abcdefghijklmnopqrstuvwxyz0123456789";

    transport
        .request(
            "session/update",
            json!({
                "stdout": format!("OPENROUTER_API_KEY={openrouter_key}"),
                "message": format!("using token {github_token} for request"),
                "header_hint": "Authorization: Bearer live-token-12345",
                // Only the shared catalog knows `npm_`; the trace must follow it.
                "registry_only": format!("publish with {npm_token}"),
                "safe": "sk-feature-branch",
            }),
        )
        .expect("send request");
    let _sent = rx.try_recv().expect("request frame");

    let event = only_trace_event(&events);
    assert_eq!(event["frame"]["params"]["stdout"], json!("[redacted]"));
    assert_eq!(event["frame"]["params"]["message"], json!("[redacted]"));
    assert_eq!(event["frame"]["params"]["header_hint"], json!("[redacted]"));
    assert_eq!(
        event["frame"]["params"]["registry_only"],
        json!("[redacted]")
    );
    assert_eq!(event["frame"]["params"]["safe"], json!("sk-feature-branch"));
}

#[test]
fn acp_trace_redacts_provider_env_key_values_without_known_prefix() {
    let (trace, events) = trace_capture();
    let (tx, mut rx) = mpsc::unbounded_channel::<Value>();
    let transport = ChannelTransport {
        request_tx: Some(tx),
        response_rx: None,
        next_id: AtomicU64::new(1),
        acp_trace: Some(trace),
        engine_thread: None,
        engine_control: None,
        response_trace_thread: None,
        startup_observation: Default::default(),
        compiler_wrapper_observation: None,
        session_policy: None,
        github_login_can_be_offered: false,
    };

    transport
        .request(
            "session/update",
            json!({
                "FIREWORKS_API_KEY": "fireworks-dotenv-secret",
                "TOGETHER_AI_API_KEY": "together-dotenv-secret",
                "safe": "visible",
            }),
        )
        .expect("send request");
    let _sent = rx.try_recv().expect("request frame");

    let event = only_trace_event(&events);
    assert_eq!(
        event["frame"]["params"]["FIREWORKS_API_KEY"],
        json!("[redacted]")
    );
    assert_eq!(
        event["frame"]["params"]["TOGETHER_AI_API_KEY"],
        json!("[redacted]")
    );
    assert_eq!(event["frame"]["params"]["safe"], json!("visible"));
}

#[test]
fn acp_trace_redacts_secret_assignment_strings_without_known_prefix() {
    let (trace, events) = trace_capture();
    let (tx, mut rx) = mpsc::unbounded_channel::<Value>();
    let transport = ChannelTransport {
        request_tx: Some(tx),
        response_rx: None,
        next_id: AtomicU64::new(1),
        acp_trace: Some(trace),
        engine_thread: None,
        engine_control: None,
        response_trace_thread: None,
        startup_observation: Default::default(),
        compiler_wrapper_observation: None,
        session_policy: None,
        github_login_can_be_offered: false,
    };

    transport
        .request(
            "session/update",
            json!({
                "stdout": "FIREWORKS_API_KEY=fireworks-dotenv-secret",
                "message": "x-api-key: provider-secret-key",
                "safe": "Set FIREWORKS_API_KEY in your environment",
            }),
        )
        .expect("send request");
    let _sent = rx.try_recv().expect("request frame");

    let event = only_trace_event(&events);
    assert_eq!(event["frame"]["params"]["stdout"], json!("[redacted]"));
    assert_eq!(event["frame"]["params"]["message"], json!("[redacted]"));
    assert_eq!(
        event["frame"]["params"]["safe"],
        json!("Set FIREWORKS_API_KEY in your environment")
    );
}

#[test]
fn acp_trace_redacts_authorization_scheme_assignments_without_known_prefix() {
    let (trace, events) = trace_capture();
    let (tx, mut rx) = mpsc::unbounded_channel::<Value>();
    let transport = ChannelTransport {
        request_tx: Some(tx),
        response_rx: None,
        next_id: AtomicU64::new(1),
        acp_trace: Some(trace),
        engine_thread: None,
        engine_control: None,
        response_trace_thread: None,
        startup_observation: Default::default(),
        compiler_wrapper_observation: None,
        session_policy: None,
        github_login_can_be_offered: false,
    };

    transport
        .request(
            "session/update",
            json!({
                "basic_hint": "Authorization: Basic provider-basic-secret",
                "json_hint": r#"{"Authorization":"Token provider-token-secret"}"#,
                "safe": "Authorization header name without a value",
            }),
        )
        .expect("send request");
    let _sent = rx.try_recv().expect("request frame");

    let event = only_trace_event(&events);
    assert_eq!(event["frame"]["params"]["basic_hint"], json!("[redacted]"));
    assert_eq!(event["frame"]["params"]["json_hint"], json!("[redacted]"));
    assert_eq!(
        event["frame"]["params"]["safe"],
        json!("Authorization header name without a value")
    );
}

#[test]
fn acp_trace_redacts_escaped_newline_secret_assignment_strings() {
    let (trace, events) = trace_capture();
    let (tx, mut rx) = mpsc::unbounded_channel::<Value>();
    let transport = ChannelTransport {
        request_tx: Some(tx),
        response_rx: None,
        next_id: AtomicU64::new(1),
        acp_trace: Some(trace),
        engine_thread: None,
        engine_control: None,
        response_trace_thread: None,
        startup_observation: Default::default(),
        compiler_wrapper_observation: None,
        session_policy: None,
        github_login_can_be_offered: false,
    };

    transport
        .request(
            "session/update",
            json!({
                "stdout": r#"FIREWORKS_API_KEY=fireworks-escaped-secret\nx-api-key: provider-secret-key"#,
                "safe": "Set FIREWORKS_API_KEY in your environment",
            }),
        )
        .expect("send request");
    let _sent = rx.try_recv().expect("request frame");

    let event = only_trace_event(&events);
    assert_eq!(event["frame"]["params"]["stdout"], json!("[redacted]"));
    assert_eq!(
        event["frame"]["params"]["safe"],
        json!("Set FIREWORKS_API_KEY in your environment")
    );
}

#[test]
fn acp_trace_records_inbound_frames_with_redaction() {
    let (trace, events) = trace_capture();
    let (engine_tx, mut client_rx, trace_thread) = traced_response_channel(Some(trace));
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .expect("runtime");
    let raw = json!({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "authorization": "Bearer abc123",
            "safe": "visible",
        },
    })
    .to_string();

    engine_tx.send(raw.clone()).expect("send engine frame");
    let forwarded = runtime
        .block_on(client_rx.recv())
        .expect("forwarded client frame");
    assert_eq!(forwarded, raw);

    drop(engine_tx);
    drop(client_rx);
    trace_thread
        .expect("trace forwarder")
        .join()
        .expect("join trace forwarder");

    let event = only_trace_event(&events);
    assert_eq!(event["direction"], json!("inbound"));
    assert_eq!(event["kind"], json!("notification"));
    assert_eq!(event["method"], json!("session/update"));
    assert!(event.get("id").is_none());
    assert_eq!(
        event["frame"]["params"]["authorization"],
        json!("[redacted]")
    );
    assert_eq!(event["frame"]["params"]["safe"], json!("visible"));
}
