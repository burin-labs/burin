//! Local session control: a stop or a steer sent over this session's control
//! socket by another process on the same machine.
//!
//! These drive the real socket rather than calling the handler directly. A
//! frame is written to a real Unix socket by a real client, parsed by the real
//! endpoint, delivered on the real inbox, and only then applied. Calling
//! `apply_session_control` with a hand-built control would prove the handler
//! and nothing about whether a control can reach it, which is the whole claim.
//!
//! Each case runs on a multi-threaded runtime on purpose. The client blocks on
//! its read until the session answers, so a single-threaded runtime would park
//! the socket's own handler behind that blocked join and the test would hang
//! rather than fail.

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;

use burin_tui_engine::ChannelTransport;
use burin_tui_headless::control_socket;
use burin_tui_state::MessageRole;
use serde_json::{json, Value};

use super::super::actions::submit_prompt;
use super::super::*;

/// A socket path unique to one test, short enough to bind everywhere.
fn test_socket_path(tag: &str) -> PathBuf {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_nanos())
        .unwrap_or_default();
    PathBuf::from(format!(
        "/tmp/burin-ctl-test-{tag}-{}.sock",
        nanos % 1_000_000_000
    ))
}

/// Speak one JSON-RPC request over the socket the way another process does,
/// and return the reply frame.
fn send_control(path: &std::path::Path, request: Value) -> Value {
    let mut stream = UnixStream::connect(path).expect("connect to the control socket");
    let mut line = serde_json::to_string(&request).expect("encode request");
    line.push('\n');
    stream.write_all(line.as_bytes()).expect("write request");
    stream.flush().expect("flush request");
    let mut reply = String::new();
    BufReader::new(stream)
        .read_line(&mut reply)
        .expect("read reply");
    serde_json::from_str(&reply).expect("decode reply")
}

fn steer_params(text: &str) -> Value {
    burin_tui_protocol::session_prompt_delivery_params(
        "sess-1",
        burin_tui_protocol::PromptDelivery::Steer,
        vec![json!({ "type": "text", "text": text })],
        None,
        None,
    )
}

/// Harn inserts the delivery prompt `frame` sent, which is what answers the
/// controller.
fn insert(app: &mut App, frame: &Value) {
    apply_render_event(
        app,
        &burin_tui_engine::RenderEvent::Response {
            id: frame["id"].clone(),
            result: json!({ "messageId": frame["params"]["messageId"] }),
        },
    );
}

fn user_message_texts(app: &App) -> Vec<String> {
    app.timeline
        .messages()
        .filter(|message| message.role == MessageRole::User)
        .map(|message| message.text.clone())
        .collect()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_steer_from_another_process_lands_in_the_transcript() {
    // The falsifier. A steer written to the socket by a separate client must
    // reach the running session, appear in its transcript, and go out as a
    // steer delivery rather than as a new turn. The controller is answered
    // only once Harn inserted it.
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);
    assert!(app.is_turn_active());

    let path = test_socket_path("steer");
    let handle = control_socket::bind(&path).expect("bind the control socket");
    handle.publish_session("sess-1");
    let mut inbox = handle.take_inbox().expect("the inbox is available once");

    let client_path = path.clone();
    let client = std::thread::spawn(move || {
        send_control(
            &client_path,
            json!({
                "jsonrpc": "2.0",
                "id": 1,
                "method": "session/prompt",
                "params": steer_params("actually use auth_v2.go"),
            }),
        )
    });

    let control = inbox.recv().await.expect("the control reached the session");
    app.apply_session_control(&transport, control)
        .expect("apply the control");

    // It went out as a steer against the running turn, not as a new one.
    let frame = requests.try_recv().expect("a request was sent");
    assert_eq!(frame["method"], json!("session/prompt"));
    assert_eq!(frame["params"]["delivery"], json!("steer"));
    assert_eq!(frame["params"]["sessionId"], json!("sess-1"));
    insert(&mut app, &frame);

    let reply = client.join().expect("the client finished");
    assert!(
        reply.get("error").is_none(),
        "the controller was refused: {reply}"
    );
    // The shape the shipped controller parses, not a private one.
    assert_eq!(reply["result"]["delivery"], json!("inserted"));
    assert_eq!(reply["result"]["method"], json!("session/prompt"));
    assert_eq!(reply["result"]["messageId"], frame["params"]["messageId"]);

    // It is in the transcript the person is looking at.
    assert!(
        user_message_texts(&app).contains(&"actually use auth_v2.go".to_string()),
        "the steer is missing from the transcript: {:?}",
        user_message_texts(&app)
    );

    assert_eq!(
        app.active_prompt_id,
        Some(7),
        "a steer must not replace the running turn"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_stop_from_another_process_cancels_the_running_turn() {
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);
    // A tool is in flight, so this proves the stop reaches the work rather
    // than only ending the turn bookkeeping.
    app.timeline.begin_turn();
    app.timeline.begin_tool_call("tc_1", "shell");
    assert!(app.is_turn_active());
    assert!(
        !app.timeline
            .tool_call("tc_1")
            .expect("the tool call is in flight")
            .status
            .is_terminal(),
        "the tool call must still be running before the stop"
    );

    let path = test_socket_path("stop");
    let handle = control_socket::bind(&path).expect("bind the control socket");
    handle.publish_session("sess-1");
    let mut inbox = handle.take_inbox().expect("the inbox is available once");

    let client_path = path.clone();
    let client = std::thread::spawn(move || {
        send_control(
            &client_path,
            json!({ "jsonrpc": "2.0", "id": 1, "method": "session/cancel" }),
        )
    });

    let control = inbox.recv().await.expect("the control reached the session");
    app.apply_session_control(&transport, control)
        .expect("apply the control");

    let reply = client.join().expect("the client finished");
    assert!(
        reply.get("error").is_none(),
        "the controller was refused: {reply}"
    );
    assert_eq!(reply["result"]["delivery"], json!("accepted"));
    assert_eq!(reply["result"]["method"], json!("session/cancel"));
    // Counted before the cancel marked the in-flight row terminal, so the
    // position is where the control actually fired rather than one inflated
    // by the stop itself.
    assert_eq!(reply["result"]["firedAtToolCalls"], json!(0));

    let frame = requests.try_recv().expect("a cancel was sent");
    assert_eq!(frame["method"], json!("session/cancel"));
    assert_eq!(frame["params"]["sessionId"], json!("sess-1"));
    assert!(
        !app.is_turn_active(),
        "the turn is still running after a stop"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_control_before_the_session_is_addressable_is_refused_by_name() {
    // The negative control the control-events skill requires, in the form this
    // transport can express: the endpoint serves exactly one session, so a
    // control naming work that is not there is one that arrives before the
    // session exists. It must be refused loudly, and must not reach the loop.
    let path = test_socket_path("unaddressable");
    let handle = control_socket::bind(&path).expect("bind the control socket");
    let mut inbox = handle.take_inbox().expect("the inbox is available once");

    let client_path = path.clone();
    let reply = std::thread::spawn(move || {
        send_control(
            &client_path,
            json!({ "jsonrpc": "2.0", "id": 1, "method": "session/cancel" }),
        )
    })
    .join()
    .expect("the client finished");

    assert!(
        reply.get("error").is_some(),
        "an unaddressable session answered a control: {reply}"
    );
    // Nothing was delivered, so a session that was running would still be.
    assert!(
        inbox.try_recv().is_err(),
        "a refused control still reached the loop"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_steer_with_no_running_turn_is_refused_rather_than_started() {
    // A steer redirects a running turn. With none, submitting the text would
    // quietly start a new turn instead, which is a different capability and
    // one this transport refuses by name.
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    assert!(!app.is_turn_active());

    let path = test_socket_path("idle-steer");
    let handle = control_socket::bind(&path).expect("bind the control socket");
    handle.publish_session("sess-1");
    let mut inbox = handle.take_inbox().expect("the inbox is available once");

    let client_path = path.clone();
    let client = std::thread::spawn(move || {
        send_control(
            &client_path,
            json!({
                "jsonrpc": "2.0",
                "id": 1,
                "method": "session/prompt",
                "params": steer_params("go"),
            }),
        )
    });

    let control = inbox.recv().await.expect("the control reached the session");
    app.apply_session_control(&transport, control)
        .expect("apply the control");

    let reply = client.join().expect("the client finished");
    let message = reply["error"]["message"].as_str().unwrap_or_default();
    assert!(
        message.contains("no turn is running"),
        "the refusal did not name the reason: {reply}"
    );
    assert!(
        requests.try_recv().is_err(),
        "a refused steer still sent a frame"
    );
    assert!(
        user_message_texts(&app).is_empty(),
        "a refused steer still wrote to the transcript"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_steer_waits_until_a_parked_prompt_reaches_the_wire() {
    let repo = super::slash_model::init_git_repo();
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(repo.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".into());
    app.composer.set_text("run the tests");
    submit_prompt(&mut app, &transport).expect("submit prompt");
    assert!(app.turn_in_flight());
    let saved = requests.try_recv().expect("save request");
    assert_eq!(saved["method"], json!("session/save_prompt"));
    assert!(app.turn_waiting_for_checkpoint());

    let path = test_socket_path("checkpoint-steer");
    let handle = control_socket::bind(&path).expect("bind the control socket");
    handle.publish_session("sess-1");
    let mut inbox = handle.take_inbox().expect("the inbox is available once");

    let client_path = path.clone();
    let client = std::thread::spawn(move || {
        send_control(
            &client_path,
            json!({
                "jsonrpc": "2.0",
                "id": 1,
                "method": "session/prompt",
                "params": steer_params("also lint"),
            }),
        )
    });

    let control = inbox.recv().await.expect("the control reached the session");
    app.apply_session_control(&transport, control)
        .expect("apply the control");

    let reply = client.join().expect("the client finished");
    let message = reply["error"]["message"].as_str().unwrap_or_default();
    assert!(
        message.contains("the turn has not started"),
        "the refusal did not name the checkpoint boundary: {reply}"
    );
    assert!(requests.try_recv().is_err(), "a refused steer sent a frame");
    assert_eq!(user_message_texts(&app), vec!["run the tests"]);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_stop_is_refused_until_a_parked_prompt_reaches_the_wire() {
    let repo = super::slash_model::init_git_repo();
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(repo.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".into());
    app.composer.set_text("run the tests");
    submit_prompt(&mut app, &transport).expect("submit prompt");
    assert!(app.turn_in_flight());
    let saved = requests.try_recv().expect("save request");
    assert_eq!(saved["method"], json!("session/save_prompt"));
    assert!(app.turn_waiting_for_checkpoint());

    let path = test_socket_path("checkpoint-stop");
    let handle = control_socket::bind(&path).expect("bind the control socket");
    handle.publish_session("sess-1");
    let mut inbox = handle.take_inbox().expect("the inbox is available once");

    let client_path = path.clone();
    let client = std::thread::spawn(move || {
        send_control(
            &client_path,
            json!({ "jsonrpc": "2.0", "id": 1, "method": "session/cancel" }),
        )
    });

    let control = inbox.recv().await.expect("the control reached the session");
    app.apply_session_control(&transport, control)
        .expect("apply the control");

    let reply = client.join().expect("the client finished");
    let message = reply["error"]["message"].as_str().unwrap_or_default();
    assert!(
        message.contains("the turn has not started"),
        "the refusal did not name the checkpoint boundary: {reply}"
    );
    assert!(
        requests.try_recv().is_err(),
        "a refused stop still sent a frame"
    );
    assert!(app.pending_checkpoint_submission.is_some());
    assert!(app.turn_waiting_for_checkpoint());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_stop_with_no_running_turn_is_refused_rather_than_answered_as_done() {
    // The keyboard path returns early on an idle session. Routed through it
    // unguarded, a stop that stopped nothing would report success, and the
    // controller could not tell that apart from a turn it had just ended.
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    assert!(!app.is_turn_active());

    let path = test_socket_path("idle-stop");
    let handle = control_socket::bind(&path).expect("bind the control socket");
    handle.publish_session("sess-1");
    let mut inbox = handle.take_inbox().expect("the inbox is available once");

    let client_path = path.clone();
    let client = std::thread::spawn(move || {
        send_control(
            &client_path,
            json!({ "jsonrpc": "2.0", "id": 1, "method": "session/cancel" }),
        )
    });

    let control = inbox.recv().await.expect("the control reached the session");
    app.apply_session_control(&transport, control)
        .expect("apply the control");

    let reply = client.join().expect("the client finished");
    let message = reply["error"]["message"].as_str().unwrap_or_default();
    assert!(
        message.contains("nothing was stopped"),
        "the refusal did not name the reason: {reply}"
    );
    assert!(
        requests.try_recv().is_err(),
        "a refused stop still sent a frame"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_applied_control_is_counted_and_a_refused_one_is_not() {
    // Found by driving a real session by hand, not by a test: status reported
    // `remoteControlsAccepted: 0` after a steer the session had applied, so a
    // controller polling the endpoint was told the control never happened.
    // The count is the only thing that carries that fact back, which makes a
    // stuck zero indistinguishable from a session ignoring its socket.
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);

    let path = test_socket_path("counted");
    let handle = control_socket::bind(&path).expect("bind the control socket");
    handle.publish_session("sess-1");
    let mut inbox = handle.take_inbox().expect("the inbox is available once");
    // A temp project, because adopting publishes a record and a shared root
    // would leave one behind for every run of this test.
    let project = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut binding =
        crate::core::SessionControlBinding::new(project.path(), &path, handle.clone());
    binding
        .adopt("sess-1")
        .expect("publish the endpoint identity");
    app.session_control = Some(binding);

    // The measured zero: nothing has been accepted yet, and the counter says so.
    assert_eq!(handle.status().remote_controls_accepted, 0);

    let steer = json!({
        "jsonrpc": "2.0",
        "id": 1,
        "method": "session/prompt",
        "params": steer_params("use auth_v2.go"),
    });
    let client_path = path.clone();
    let client = std::thread::spawn(move || send_control(&client_path, steer));
    let control = inbox.recv().await.expect("the control reached the session");
    app.apply_session_control(&transport, control)
        .expect("apply the control");
    let frame = requests.try_recv().expect("the steer went out");
    insert(&mut app, &frame);
    client.join().expect("the client finished");

    assert_eq!(
        handle.status().remote_controls_accepted,
        1,
        "an applied steer was not counted, so status reports it never happened"
    );

    // The negative control. A refusal is not an acceptance, so the count must
    // stay where it is rather than counting frames that were turned away.
    app.active_prompt_id = None;
    assert!(!app.is_turn_active());
    let client_path = path.clone();
    let client = std::thread::spawn(move || {
        send_control(
            &client_path,
            json!({ "jsonrpc": "2.0", "id": 2, "method": "session/cancel" }),
        )
    });
    let control = inbox.recv().await.expect("the control reached the session");
    app.apply_session_control(&transport, control)
        .expect("apply the control");
    let reply = client.join().expect("the client finished");
    assert!(
        reply.get("error").is_some(),
        "the idle stop was not refused"
    );
    assert_eq!(
        handle.status().remote_controls_accepted,
        1,
        "a refused control was counted as accepted"
    );
}

/// Endpoint identity after a session switch.
///
/// Each runs on a runtime because binding the endpoint spawns its accept
/// task; a plain test panics in `bind` rather than failing on the claim.
///
/// These enter at `adopt_loaded_session_snapshot`, the function that actually
/// replaces `session_id`, rather than calling the refresh directly. A test that
/// refreshed by hand would keep passing with the production call site deleted,
/// which is exactly the defect being fixed: the identity mutation existed and
/// nothing hung off it.
mod session_switch {
    use super::*;

    fn bind_for(
        root: &std::path::Path,
        tag: &str,
        session: &str,
    ) -> (App, control_socket::ControlHandle) {
        let mut app = App::new_with_project_root(root.to_string_lossy().into_owned());
        let path = test_socket_path(tag);
        let handle = control_socket::bind(&path).expect("bind the control socket");
        let mut binding = crate::core::SessionControlBinding::new(root, &path, handle.clone());
        binding.adopt(session).expect("publish the first identity");
        app.session_id = Some(session.to_string());
        app.session_control = Some(binding);
        (app, handle)
    }

    #[tokio::test]
    async fn loading_a_session_republishes_the_identity_and_moves_the_record() {
        let project = crate::core::tests::canonical_tempdir().expect("tempdir");
        let (mut app, handle) = bind_for(project.path(), "switch", "sess-old");

        // The measured starting point, so the assertion below cannot pass by
        // the endpoint having always named the new session.
        assert_eq!(handle.status().session_id.as_deref(), Some("sess-old"));
        assert!(
            burin_tui_host::session_control_endpoint::read(project.path(), "sess-old").is_some()
        );

        app.adopt_loaded_session_snapshot("sess-new", &json!({}));

        // What the shipped client matches the caller's argument against. With
        // this still reading `sess-old`, naming the live session is refused
        // and the wildcard is answered with the wrong identity.
        assert_eq!(
            handle.status().session_id.as_deref(),
            Some("sess-new"),
            "the endpoint still answers for the session that was active at startup"
        );

        // Discovery has to find the session a person is looking at, under its
        // own name, pointing at the socket that is actually bound.
        let record = burin_tui_host::session_control_endpoint::read(project.path(), "sess-new")
            .expect("the new session has a record");
        assert_eq!(record.session_id, "sess-new");
        assert!(record.is_live());
        assert!(
            burin_tui_host::session_control_endpoint::read(project.path(), "sess-old").is_none(),
            "the previous session is still advertised on a socket it no longer owns"
        );
        let live = burin_tui_host::session_control_endpoint::live_endpoints(project.path());
        assert_eq!(live.len(), 1, "a session switch left two live records");
    }

    #[tokio::test]
    async fn a_session_switch_without_an_endpoint_does_not_create_one() {
        // The negative control for the call site. Binding is optional — it is
        // skipped when the socket path is unusable — so the refresh must stay
        // a no-op there rather than publishing a record for a socket nothing
        // is serving.
        let project = crate::core::tests::canonical_tempdir().expect("tempdir");
        let mut app = App::new_with_project_root(project.path().to_string_lossy().into_owned());
        app.session_id = Some("sess-old".into());
        assert!(app.session_control.is_none());

        app.adopt_loaded_session_snapshot("sess-new", &json!({}));

        assert!(app.session_control.is_none());
        assert!(
            burin_tui_host::session_control_endpoint::live_endpoints(project.path()).is_empty(),
            "a session switch published a record with no endpoint bound"
        );
    }

    #[tokio::test]
    async fn a_failed_republish_withdraws_the_endpoint_instead_of_keeping_the_old_record() {
        // Fail-closed. A record naming a session this process no longer runs
        // points a controller at a live socket under a stale identity, and the
        // next thing that controller does is send a stop. Withdrawing is the
        // only answer that cannot end the wrong work.
        let project = crate::core::tests::canonical_tempdir().expect("tempdir");
        let (mut app, handle) = bind_for(project.path(), "failswitch", "sess-old");
        assert_eq!(handle.status().session_id.as_deref(), Some("sess-old"));

        // Make the next publish fail without touching the code under test:
        // the agents directory becomes a file, so creating it cannot succeed.
        let agents = project.path().join(".burin").join("agents");
        std::fs::remove_dir_all(&agents).expect("clear the agents directory");
        std::fs::write(&agents, b"not a directory").expect("occupy the path");

        app.adopt_loaded_session_snapshot("sess-new", &json!({}));

        assert!(
            app.session_control.is_none(),
            "a failed republish left the endpoint advertised under a stale identity"
        );
        assert!(
            burin_tui_host::session_control_endpoint::read(project.path(), "sess-old").is_none(),
            "the previous session's record survived a failed republish"
        );
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_steer_is_steered_even_when_the_composer_is_set_to_queue() {
    // The composer's mid-turn setting answers what this person's typing means
    // while a turn runs. A control on the socket has already named the verb.
    // Under `queue` the shared submit path sends a queue delivery that waits
    // for a new turn, so following the setting here would acknowledge a steer
    // the model never receives during this turn.
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);
    app.mid_turn_delivery = burin_tui_util::session_config::MidTurnDelivery::Queue;

    let path = test_socket_path("queued");
    let handle = control_socket::bind(&path).expect("bind the control socket");
    handle.publish_session("sess-1");
    let mut inbox = handle.take_inbox().expect("the inbox is available once");

    let client_path = path.clone();
    let client = std::thread::spawn(move || {
        send_control(
            &client_path,
            json!({
                "jsonrpc": "2.0",
                "id": 1,
                "method": "session/prompt",
                "params": steer_params("use auth_v2.go"),
            }),
        )
    });

    let control = inbox.recv().await.expect("the control reached the session");
    app.apply_session_control(&transport, control)
        .expect("apply the control");

    // The claim the acknowledgement makes, checked against the wire rather
    // than against the handler's own opinion.
    let frame = requests
        .try_recv()
        .expect("a steer must put a delivery prompt on the wire");
    assert_eq!(frame["method"], json!("session/prompt"));
    assert_eq!(frame["params"]["delivery"], json!("steer"));
    insert(&mut app, &frame);
    let reply = client.join().expect("the client finished");
    assert_eq!(reply["result"]["delivery"], json!("inserted"));

    // The person's setting is theirs and is not rewritten by a remote control.
    assert_eq!(
        app.mid_turn_delivery,
        burin_tui_util::session_config::MidTurnDelivery::Queue
    );
}

/// What a controller reads back about live work.
///
/// The status is the only thing a second process has to tell "there is a turn
/// to stop" from "this session is waiting for you". Publishing `running` for
/// the life of the session made those indistinguishable, which is the failure
/// a control surface must not have.
mod reported_state {
    use super::*;

    fn bound(tag: &str, project: &std::path::Path) -> (App, control_socket::ControlHandle) {
        let mut app = App::new_with_project_root(project.to_string_lossy().into_owned());
        let path = test_socket_path(tag);
        let handle = control_socket::bind(&path).expect("bind the control socket");
        let mut binding = crate::core::SessionControlBinding::new(project, &path, handle.clone());
        binding.adopt("sess-1").expect("publish");
        app.session_id = Some("sess-1".into());
        app.session_control = Some(binding);
        (app, handle)
    }

    #[tokio::test]
    async fn an_idle_session_does_not_report_live_work() {
        let project = crate::core::tests::canonical_tempdir().expect("tempdir");
        let (mut app, handle) = bound("state-idle", project.path());
        // The measured starting point: adopting publishes `running`, which is
        // exactly the state this fixes, so the assertion cannot pass because
        // nothing ever said `running`.
        assert_eq!(handle.status().state, "running");
        assert!(!app.is_turn_active());

        app.sync_session_control_state();

        assert_eq!(
            handle.status().state,
            "idle",
            "an idle session reported live work to stop"
        );
    }

    #[tokio::test]
    async fn a_running_turn_reports_running_and_going_idle_clears_it() {
        let project = crate::core::tests::canonical_tempdir().expect("tempdir");
        let (mut app, handle) = bound("state-running", project.path());
        app.active_prompt_id = Some(7);

        app.sync_session_control_state();
        assert_eq!(handle.status().state, "running");

        // The natural end, not a stop: the turn settles and the next pass
        // through the loop reports it.
        app.active_prompt_id = None;
        app.sync_session_control_state();
        assert_eq!(
            handle.status().state,
            "idle",
            "a turn that ended on its own still reported as running"
        );
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_stop_over_the_socket_leaves_the_status_idle() {
        // Driven over the real socket, because the claim is about what a
        // controller reads back after its own stop rather than about a field.
        let project = crate::core::tests::canonical_tempdir().expect("tempdir");
        let (transport, _requests) = ChannelTransport::for_test();
        let mut app = App::new_with_project_root(project.path().to_string_lossy().into_owned());
        let path = test_socket_path("state-stop");
        let handle = control_socket::bind(&path).expect("bind the control socket");
        let mut binding =
            crate::core::SessionControlBinding::new(project.path(), &path, handle.clone());
        binding.adopt("sess-1").expect("publish");
        let mut inbox = handle.take_inbox().expect("the inbox is available once");
        app.session_id = Some("sess-1".into());
        app.session_control = Some(binding);
        app.active_prompt_id = Some(7);
        app.timeline.begin_turn();
        app.timeline.begin_tool_call("tc_1", "shell");

        app.sync_session_control_state();
        assert_eq!(handle.status().state, "running");

        let client_path = path.clone();
        let client = std::thread::spawn(move || {
            send_control(
                &client_path,
                json!({ "jsonrpc": "2.0", "id": 1, "method": "session/cancel" }),
            )
        });
        let control = inbox.recv().await.expect("the control reached the session");
        app.apply_session_control(&transport, control)
            .expect("apply the stop");
        let reply = client.join().expect("the client finished");
        assert_eq!(reply["result"]["delivery"], json!("accepted"));
        assert!(!app.is_turn_active(), "the stop did not end the turn");

        // The loop's next pass is what a controller's next poll would see.
        app.sync_session_control_state();
        assert_eq!(
            handle.status().state,
            "idle",
            "after an accepted stop the status still reported live work"
        );
    }

    #[tokio::test]
    async fn leaving_reports_a_session_that_can_no_longer_be_controlled() {
        let project = crate::core::tests::canonical_tempdir().expect("tempdir");
        let (mut app, handle) = bound("state-finished", project.path());
        app.sync_session_control_state();
        assert_eq!(handle.status().state, "idle");

        app.finish_session_control();

        assert_eq!(handle.status().state, "finished");
    }
}
