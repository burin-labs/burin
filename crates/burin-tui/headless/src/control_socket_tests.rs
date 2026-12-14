//! Unit falsifiers for the run control socket's frame handling.
//!
//! These pin the two things a wrong implementation gets away with silently: a
//! `session/prompt` whose delivery is absent or wrong being treated as a steer,
//! and a control accepted before the run has a session to apply it to. Both
//! would read as success at the client and change nothing in the run.

use super::*;
use burin_tui_protocol::{session_prompt_delivery_params, PromptDelivery};

fn steer_frame(blocks: Vec<Value>, message_id: Option<&str>) -> Value {
    session_prompt_delivery_params("session-1", PromptDelivery::Steer, blocks, message_id, None)
}

#[test]
fn a_prompt_without_a_delivery_is_refused_rather_than_defaulted() {
    // A plain `session/prompt` starts a new turn; it is not a steer.
    let error = parse_steer(&json!({"prompt": [{"type": "text", "text": "go left"}]}))
        .expect_err("an absent delivery must not default to steer");
    assert!(
        error.contains("requires delivery"),
        "the refusal names the missing field: {error}"
    );
}

#[test]
fn a_queue_delivery_is_refused_on_this_socket() {
    // `queue` is a real delivery, and it waits for the run's turn to end.
    // Accepting it here would let a controller believe it steered a run it
    // only queued behind.
    let error = parse_steer(&session_prompt_delivery_params(
        "session-1",
        PromptDelivery::Queue,
        vec![json!({"type": "text", "text": "go left"})],
        None,
        None,
    ))
    .expect_err("queue must not be served as a steer");
    assert!(
        error.contains("queue"),
        "the refusal names the delivery: {error}"
    );
}

#[test]
fn an_empty_steer_is_refused() {
    parse_steer(&steer_frame(
        vec![json!({"type": "text", "text": "   "})],
        None,
    ))
    .expect_err("whitespace is not an instruction");
}

#[test]
fn a_frame_from_the_shared_builder_parses() {
    // The class-killer. A hand-written frame stays green while the parser
    // reads a key the one builder every surface uses does not write, which
    // once refused a live steer while three passing tests said otherwise.
    let (text, message_id, goal) = parse_steer(&steer_frame(
        vec![
            json!({"type": "text", "text": "go "}),
            json!({"type": "text", "text": "left"}),
        ],
        Some("m-7"),
    ))
    .expect("the shared builder's own frame must parse");
    assert_eq!(text, "go left");
    assert_eq!(goal, None);
    assert_eq!(
        message_id.as_deref(),
        Some("m-7"),
        "the controller's id reaches Harn"
    );
}

#[test]
fn explicit_goal_is_validated_by_the_runtime_contract_and_preserved() {
    let frame = session_prompt_delivery_params(
        "session-1",
        PromptDelivery::Steer,
        vec![json!({"type": "text", "text": "explain this file"})],
        Some("retarget-1"),
        Some("  Explain without changes.  "),
    );
    let (_, _, goal) = parse_steer(&frame).expect("explicit goal parses");
    assert_eq!(
        goal.expect("goal preserved").objective,
        "Explain without changes."
    );
    for malformed in [
        json!({}),
        json!({"objective": " "}),
        json!({"objective": 4}),
        json!({"objective": "valid", "extra": true}),
    ] {
        let mut frame = frame.clone();
        frame["_meta"]["harn"]["goal"] = malformed;
        assert!(
            parse_steer(&frame).is_err(),
            "invalid goal must not be accepted as an amendment: {frame}"
        );
    }
    let mut frame = frame;
    frame["_meta"]["harn"]["goal"] = Value::Null;
    assert_eq!(
        parse_steer(&frame).unwrap().2,
        None,
        "the runtime treats null as an omitted goal"
    );
}

#[test]
fn status_starts_as_starting_and_names_no_session() {
    let state = EndpointState {
        started: std::time::Instant::now(),
        state: Mutex::new("starting"),
        session_id: Mutex::new(None),
        settled_tool_calls: AtomicU64::new(0),
        settled_measured: AtomicBool::new(false),
        accepted: AtomicU64::new(0),
        declared_pending: AtomicU64::new(2),
        declared_measured: AtomicBool::new(true),
        spend: Mutex::new(None),
        asks: None,
    };
    let status = state.snapshot();
    assert_eq!(status.state, "starting");
    assert_eq!(status.session_id, None);
    // The load-bearing half: a controller must be able to tell "not addressable
    // yet" from "ran and finished", and both have no session id in a naive
    // implementation.
    assert_eq!(status.declared_controls_pending, Some(2));

    let encoded = serde_json::to_value(&status).expect("status serializes");
    assert_eq!(encoded["state"], json!("starting"));
    assert_eq!(encoded["declaredControlsPending"], json!(2));
    assert!(
        encoded.get("sessionId").is_some(),
        "the key is present and null rather than absent: {encoded}"
    );
}

#[test]
fn a_counter_nothing_measured_is_absent_and_a_measured_zero_is_reported() {
    // A surface that does not count tool calls must not claim it counted none.
    // The interactive surface publishes neither counter, and a controller
    // reading a hardcoded zero would believe a busy session had done nothing.
    let unmeasured = EndpointState {
        started: std::time::Instant::now(),
        state: Mutex::new("running"),
        session_id: Mutex::new(Some("sess-1".to_string())),
        settled_tool_calls: AtomicU64::new(0),
        settled_measured: AtomicBool::new(false),
        accepted: AtomicU64::new(0),
        declared_pending: AtomicU64::new(0),
        declared_measured: AtomicBool::new(false),
        spend: Mutex::new(None),
        asks: None,
    };
    let status = unmeasured.snapshot();
    assert_eq!(status.settled_tool_calls, None);
    assert_eq!(status.declared_controls_pending, None);
    let encoded = serde_json::to_value(&status).expect("status serializes");
    assert!(
        encoded.get("settledToolCalls").is_none(),
        "an unmeasured counter was reported: {encoded}"
    );
    assert!(
        encoded.get("declaredControlsPending").is_none(),
        "an unmeasured counter was reported: {encoded}"
    );

    // The other side of the same distinction: a run that measured and found
    // zero says zero, and must not be collapsed into "unmeasured".
    let measured = EndpointState {
        started: std::time::Instant::now(),
        state: Mutex::new("running"),
        session_id: Mutex::new(Some("sess-1".to_string())),
        settled_tool_calls: AtomicU64::new(0),
        settled_measured: AtomicBool::new(true),
        accepted: AtomicU64::new(0),
        declared_pending: AtomicU64::new(0),
        declared_measured: AtomicBool::new(true),
        spend: Mutex::new(Some(SpendStatus {
            known_cost_usd: 0.0,
            complete: false,
            model_calls: 1,
        })),
        asks: None,
    };
    let encoded = serde_json::to_value(measured.snapshot()).expect("status serializes");
    assert_eq!(encoded["settledToolCalls"], json!(0));
    assert_eq!(encoded["declaredControlsPending"], json!(0));
    // An unpriced call leaves a $0 floor that says it is incomplete, and no
    // model call yet leaves no spend at all.
    assert_eq!(
        encoded["spend"],
        json!({"knownCostUsd": 0.0, "complete": false, "modelCalls": 1})
    );
    assert!(serde_json::to_value(unmeasured.snapshot())
        .expect("status serializes")
        .get("spend")
        .is_none());
}

#[cfg(unix)]
#[tokio::test]
async fn a_control_arriving_before_the_session_is_refused_not_queued() {
    // The product's own chooser: a short /tmp path whatever TMPDIR is (#9290).
    let path = burin_tui_host::session_control_endpoint::socket_path_for_process();
    let handle = bind(&path).expect("bind the control socket");

    let response = call(&path, method::SESSION_CANCEL, json!({"sessionId": "s-1"})).await;
    assert!(
        response["error"]["message"]
            .as_str()
            .unwrap_or_default()
            .contains("no ACP session yet"),
        "a stop before bring-up is refused: {response}"
    );

    // Negative control: the same frame after the session is published reaches
    // the inbox, so the refusal above is about readiness and not about the
    // socket rejecting every stop.
    handle.publish_session("s-1");
    let mut inbox = handle.take_inbox().expect("inbox");
    let sending = tokio::spawn({
        let path = path.clone();
        async move { call(&path, method::SESSION_CANCEL, json!({"sessionId": "s-1"})).await }
    });
    let mut control = inbox.recv().await.expect("the stop reached the run");
    assert_eq!(control.kind, RemoteControlKind::Stop);
    control.ack(Ok(json!({"delivery": "accepted"})));
    let response = sending.await.expect("client task");
    assert_eq!(response["result"]["delivery"], json!("accepted"));

    drop(handle);
    let _ = std::fs::remove_file(&path);
}

#[test]
fn an_unbindable_path_length_is_refused_before_anything_is_prepared() {
    // The kernel's own refusal arrives from `bind`, deep inside a prepared run,
    // where it reads as an executor failure. This is the same fact, named as
    // the argument mistake it is.
    let long = std::path::PathBuf::from(format!("/tmp/{}/run.sock", "x".repeat(120)));
    let error = check_path(&long).expect_err("an over-long socket path is refused");
    assert!(
        error
            .to_string()
            .contains(&MAX_SOCKET_PATH_BYTES.to_string()),
        "the refusal names the limit: {error}"
    );
    assert_eq!(
        crate::runner::exit_code_for(&format!("{error:#}")),
        crate::exit::USAGE,
        "an over-long socket path is an argument mistake and exits as one: {error}"
    );
    check_path(Path::new("/tmp/burin-run.sock")).expect("an ordinary short path is accepted");
}

#[cfg(unix)]
#[tokio::test]
async fn binding_over_a_live_socket_is_refused() {
    // The product's own chooser: a short /tmp path whatever TMPDIR is (#9290).
    let path = burin_tui_host::session_control_endpoint::socket_path_for_process();
    let first = bind(&path).expect("bind the control socket");

    let error = bind(&path).expect_err("a live socket is not stolen");
    assert!(
        error.to_string().contains("already served by a live run"),
        "the refusal names the cause: {error}"
    );

    // A dead run's socket file IS replaced, or every crashed run would poison
    // its path forever.
    drop(first);
    std::fs::write(&path, b"").expect("leave a stale non-socket file behind");
    let replaced = bind(&path).expect("a stale socket is replaced");
    drop(replaced);
    let _ = std::fs::remove_file(&path);
}

#[cfg(unix)]
#[tokio::test]
async fn an_unserved_method_is_named_rather_than_ignored() {
    // The product's own chooser: a short /tmp path whatever TMPDIR is (#9290).
    let path = burin_tui_host::session_control_endpoint::socket_path_for_process();
    let handle = bind(&path).expect("bind the control socket");
    handle.publish_session("s-1");

    let response = call(&path, "session/new", json!({})).await;
    let message = response["error"]["message"].as_str().unwrap_or_default();
    assert!(
        message.contains("session/new") && message.contains(method::SESSION_CANCEL),
        "the refusal names both the rejected method and what is served: {response}"
    );

    drop(handle);
    let _ = std::fs::remove_file(&path);
}

/// The worker pool's re-divide: a ceiling arrives on the inbox with its
/// value, and a frame without a usable one is refused at the socket.
#[cfg(unix)]
#[tokio::test]
async fn a_set_budget_reaches_the_run_with_its_ceiling() {
    let path = burin_tui_host::session_control_endpoint::socket_path_for_process();
    let handle = bind(&path).expect("bind the control socket");
    handle.publish_session("s-1");
    let mut inbox = handle.take_inbox().expect("inbox");

    let refused = call(
        &path,
        method::SESSION_SET_BUDGET,
        json!({"llm_cost_usd": -1}),
    )
    .await;
    assert_eq!(refused["error"]["code"], json!(-32602), "{refused}");

    let sending = tokio::spawn({
        let path = path.clone();
        async move {
            call(
                &path,
                method::SESSION_SET_BUDGET,
                json!({"llm_cost_usd": 1.25}),
            )
            .await
        }
    });
    let mut control = inbox.recv().await.expect("the ceiling reached the run");
    assert_eq!(control.kind, RemoteControlKind::SetBudget);
    assert_eq!(control.budget_usd, Some(1.25));
    control.ack(Ok(json!({"delivery": "accepted"})));
    let response = sending.await.expect("client task");
    assert_eq!(response["result"]["delivery"], json!("accepted"));

    drop(handle);
    let _ = std::fs::remove_file(&path);
}

#[cfg(unix)]
async fn call(path: &Path, method_name: &str, params: Value) -> Value {
    use tokio::io::AsyncWriteExt as _;

    let stream = UnixStream::connect(path).await.expect("connect");
    let (read_half, mut write_half) = stream.into_split();
    let request =
        json!({"jsonrpc": "2.0", "id": 1, "method": method_name, "params": params}).to_string();
    write_half
        .write_all(format!("{request}\n").as_bytes())
        .await
        .expect("write request");
    write_half.flush().await.expect("flush");
    let mut lines = BufReader::new(read_half).lines();
    let line = lines
        .next_line()
        .await
        .expect("read response")
        .expect("a response line");
    serde_json::from_str(&line).expect("decode response")
}
