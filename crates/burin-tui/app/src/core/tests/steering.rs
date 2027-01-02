//! Mid-turn steering. A message submitted while a turn is in flight is a
//! `session/prompt` delivery (`steer` or `queue`) rather than a new turn, and
//! renders chronologically in the timeline. Harn answers it once the message is
//! inserted, opens a turn of its own for one the running turn did not take, and
//! fails it with `-32800` when it is withdrawn first. The hard interrupt stays
//! on Esc -> `session/cancel`, preceded by withdrawing every pending message.

use super::super::actions::submit_prompt_without_checkpoint;
use super::super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_engine::RenderEvent;
use burin_tui_protocol::HarnTurnState;
use burin_tui_state::MessageRole;
use serde_json::json;

fn type_line(app: &mut App, line: &str) {
    for ch in line.chars() {
        app.composer.insert_char(ch);
    }
}

fn user_message_texts(app: &App) -> Vec<String> {
    app.timeline
        .messages()
        .filter(|message| message.role == MessageRole::User)
        .map(|message| message.text.clone())
        .collect()
}

fn inserted(request_id: u64) -> RenderEvent {
    RenderEvent::Response {
        id: json!(request_id),
        result: json!({ "messageId": "m" }),
    }
}

fn withdrawn(request_id: u64) -> RenderEvent {
    RenderEvent::Error {
        id: json!(request_id),
        code: -32800,
        message: "request cancelled".to_string(),
        data: Some(json!({ "reason": "request_cancelled", "messageId": "m" })),
    }
}

fn turn_state(state: HarnTurnState) -> RenderEvent {
    RenderEvent::TurnState {
        session_id: "sess-1".to_string(),
        state,
    }
}

#[test]
fn a_failed_send_after_a_visible_reply_keeps_the_typed_message() {
    let (transport, requests) = ChannelTransport::for_test();
    drop(requests);
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);
    app.runtime.mark_running(None);
    super::super::apply_render_event(
        &mut app,
        &RenderEvent::AgentMessageChunk {
            session_id: "sess-1".into(),
            text: "The first answer is visible.".into(),
        },
    );
    assert!(app.is_turn_active());
    assert!(app.timeline.messages().any(|message| {
        message.role == MessageRole::Assistant && message.text == "The first answer is visible."
    }));
    let message = "Now explain the next file.";
    type_line(&mut app, message);
    assert_eq!(app.composer.text(), message);

    super::super::actions::submit_prompt(&mut app, &transport)
        .expect_err("the closed engine channel must reject the send");

    assert!(
        app.composer.text() == message
            || user_message_texts(&app).iter().any(|text| text == message),
        "a rejected send must leave the submitted text in the composer or transcript"
    );
}

#[tokio::test(flavor = "current_thread")]
async fn a_failed_enter_repaints_the_message_and_error_before_the_loop_ends() {
    use burin_tui_render::{transcript_text, RenderConfig, TranscriptCache};
    use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
    use tokio::sync::mpsc;

    let root = super::canonical_tempdir().unwrap();
    let (transport, requests) = ChannelTransport::for_test();
    drop(requests);
    let mut app = App::new_with_project_root(root.path().to_string_lossy());
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);
    app.runtime.mark_running(None);
    super::super::apply_render_event(
        &mut app,
        &RenderEvent::AgentMessageChunk {
            session_id: "sess-1".into(),
            text: "The first answer is visible.".into(),
        },
    );
    let message = "Now explain the next file.";
    let (keys, mut key_rx) = mpsc::unbounded_channel();
    keys.send(AppInput::Paste(message.into())).unwrap();
    keys.send(AppInput::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )))
    .unwrap();
    drop(keys);
    let (frames, mut frame_rx) = mpsc::unbounded_channel::<String>();
    let mut finish_after_render = Some(frames);
    let mut observed_failure = false;
    let mut first_render = true;
    tokio::time::timeout(
        std::time::Duration::from_secs(3),
        super::super::run_core_with_mode(
            &mut app,
            &transport,
            &mut key_rx,
            &mut frame_rx,
            &burin_tui_input::KeyMap::defaults(),
            std::sync::Arc::new(super::NullResponder),
            true,
            |state| {
                let (text, _, _) = transcript_text(
                    &state.timeline,
                    usize::MAX,
                    &TranscriptCache::new(),
                    &RenderConfig::default(),
                    80,
                );
                let screen = text
                    .lines
                    .iter()
                    .map(|line| {
                        line.spans
                            .iter()
                            .map(|span| span.content.as_ref())
                            .collect::<String>()
                    })
                    .collect::<Vec<_>>()
                    .join("\n");
                if first_render {
                    assert!(state.is_turn_active());
                    assert!(state.approval.is_none());
                    assert_eq!(state.ui.overlay(), burin_tui_state::Overlay::None);
                    assert!(screen.contains("The first answer is visible."));
                    first_render = false;
                }
                if screen.contains(message) && screen.contains("Your message was not delivered") {
                    observed_failure = true;
                    // End the fixture only after the real loop painted both facts.
                    drop(finish_after_render.take());
                }
                Ok(())
            },
        ),
    )
    .await
    .expect("the fixture ends after the failure frame")
    .expect("a send failure must be shown, not terminate the interactive loop");
    assert!(
        observed_failure,
        "the message and failure must reach a render"
    );
}

#[test]
fn submit_during_turn_routes_to_a_steer_delivery_not_a_new_prompt() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    // Simulate an in-flight turn: a prompt id is outstanding.
    app.active_prompt_id = Some(7);
    assert!(app.is_turn_active());

    type_line(&mut app, "actually use auth_v2.go");
    submit_prompt_without_checkpoint(&mut app, &transport).expect("submit during turn");

    // The submit must NOT start a new turn: `active_prompt_id` is untouched,
    // so the original `session/prompt` is still the in-flight turn.
    assert_eq!(
        app.active_prompt_id,
        Some(7),
        "steer must not replace the active prompt turn"
    );

    let frame = req_rx.try_recv().expect("a delivery prompt");
    let request_id = frame["id"].as_u64().expect("numeric request id");
    assert_eq!(frame["method"], json!("session/prompt"));
    assert_eq!(frame["params"]["sessionId"], json!("sess-1"));
    assert_eq!(frame["params"]["delivery"], json!("steer"));
    let blocks = frame["params"]["prompt"].as_array().expect("prompt blocks");
    let text = blocks
        .iter()
        .find(|block| block["type"] == json!("text"))
        .and_then(|block| block["text"].as_str())
        .unwrap_or_default();
    assert_eq!(text, "actually use auth_v2.go");
    assert!(
        req_rx.try_recv().is_err(),
        "exactly one frame (the delivery) was sent"
    );

    // It renders chronologically in the timeline (the local user side of the
    // transcript; harn never echoes a user_message back).
    assert_eq!(
        user_message_texts(&app),
        vec!["actually use auth_v2.go".to_string()],
        "the steered message lands in the timeline"
    );
    assert_eq!(app.pending_steering.len(), 1);
    assert_eq!(app.pending_steering[0].request_id, request_id);
    assert_eq!(
        json!(app.pending_steering[0].message_id),
        frame["params"]["messageId"],
        "the row is addressable by the id Harn will answer with"
    );
    assert_eq!(
        app.pending_steering[0].status,
        PendingSteeringStatus::Queued,
        "the steered message remains visibly queued until Harn inserts it"
    );
    // The composer was consumed.
    assert!(app.composer.is_empty());
}

#[test]
fn goal_set_during_a_turn_steers_it_to_the_new_objective_and_queues_the_save() {
    // The running turn holds the session's run, so `/goal set` cannot write the
    // goal until it ends. The turn still hears it now: a steer carrying the
    // objective, which Harn uses to retarget the turn.
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);

    let notice = super::run_command(
        &mut app,
        &transport,
        "/goal set report only whether make test passed --verify make test",
    )
    .expect("goal dispatches")
    .expect("queued notice");

    let frame = req_rx.try_recv().expect("a steer delivery");
    assert_eq!(frame["method"], json!("session/prompt"));
    assert_eq!(frame["params"]["delivery"], json!("steer"));
    assert_eq!(
        frame["params"]["_meta"]["harn"]["goal"]["objective"],
        json!("report only whether make test passed"),
        "the objective leaves out the verify command"
    );
    assert_eq!(app.active_prompt_id, Some(7), "the running turn continues");
    assert_eq!(notice, "Queued /goal to run after this turn.");
    let queued = app
        .take_deferred_conversation_command()
        .expect("the save waits for the turn");
    assert_eq!(queued.name, "/goal");

    // `/goal clear` has no steer form: it only waits for the turn.
    super::run_command(&mut app, &transport, "/goal clear").expect("clear dispatches");
    assert!(req_rx.try_recv().is_err(), "a clear sends nothing mid-turn");
}

#[test]
fn an_inserted_steer_is_accepted_until_the_turn_finishes() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);

    type_line(&mut app, "focus the failing php assertion");
    submit_prompt_without_checkpoint(&mut app, &transport).expect("submit during turn");
    let frame = req_rx.try_recv().expect("a delivery prompt");
    let request_id = frame["id"].as_u64().expect("numeric request id");

    assert!(
        !apply_render_event(&mut app, &inserted(request_id)),
        "an insertion receipt does not end the turn"
    );
    assert_eq!(
        app.pending_steering[0].status,
        PendingSteeringStatus::Accepted,
        "the visible row should acknowledge accepted steering"
    );

    assert!(apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(7),
            result: json!({ "stopReason": "end_turn" }),
        },
    ));
    assert!(
        app.pending_steering.is_empty(),
        "accepted steering rows are per-turn state and clear at turn end"
    );
}

#[test]
fn a_refused_steer_stays_visible_as_failed() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);

    type_line(&mut app, "use the saved transcript");
    submit_prompt_without_checkpoint(&mut app, &transport).expect("submit during turn");
    let frame = req_rx.try_recv().expect("a delivery prompt");
    let request_id = frame["id"].as_u64().expect("numeric request id");

    apply_render_event(
        &mut app,
        &RenderEvent::Error {
            id: json!(request_id),
            code: -32602,
            message: "unsupported content".to_string(),
            data: None,
        },
    );
    assert_eq!(
        app.pending_steering[0].status,
        PendingSteeringStatus::Failed("unsupported content".to_string()),
        "failed steering must remain visible instead of being swallowed"
    );
    assert!(
        app.ui
            .notice()
            .is_some_and(|notice| notice.text.contains("not delivered")),
        "the status bar should also make the failed steer visible"
    );

    assert!(apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(7),
            result: json!({ "stopReason": "end_turn" }),
        },
    ));
    assert_eq!(
        app.pending_steering.len(),
        1,
        "failed steering rows survive turn finish until the next prompt clears them"
    );
}

#[test]
fn submit_when_idle_still_starts_a_prompt_turn() {
    // The no-turn path is unchanged: a submit with no turn in flight is a
    // normal `session/prompt` that starts a turn. A deliberately nonexistent
    // project root proves this routing-focused seam never reaches Git; focused
    // checkpoint tests exercise the production boundary separately.
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root("/burin-test/nonexistent-worktree");
    app.session_id = Some("sess-1".into());
    assert!(!app.is_turn_active());

    type_line(&mut app, "start the task");
    submit_prompt_without_checkpoint(&mut app, &transport).expect("submit when idle");

    let frame = req_rx.try_recv().expect("a session/prompt request");
    assert_eq!(frame["method"], json!("session/prompt"));
    assert_eq!(
        frame["params"]["messageId"].as_str(),
        app.host_session_controls.turn_message_id().as_deref()
    );
    assert!(frame["params"]["messageId"]
        .as_str()
        .is_some_and(|id| !id.is_empty()));
    assert!(
        app.active_prompt_id.is_some(),
        "an idle submit starts a turn"
    );
    assert_eq!(user_message_texts(&app), vec!["start the task".to_string()]);
    assert!(
        app.pending_steering.is_empty(),
        "idle prompts do not create steering rows"
    );
}

#[test]
fn submit_after_a_cancel_starts_a_new_turn_not_a_steer() {
    // burin#7454. Esc cancels the turn; the user's NEXT message is a new
    // request, not steering into the turn they just stopped. The falsifier is
    // the routed method: a steer delivery here would mean the message landed
    // inside cancelled work.
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root("/burin-test/nonexistent-worktree");
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);
    assert!(app.is_turn_active());

    super::super::events::cancel_turn(&mut app, &transport).expect("cancel turn");
    assert!(
        !app.is_turn_active(),
        "a cancel must end the turn locally so the next submit is a new turn"
    );
    // Drain the `session/cancel` notification the cancel emitted.
    let cancel_frame = req_rx.try_recv().expect("a session/cancel notification");
    assert_eq!(cancel_frame["method"], json!("session/cancel"));

    type_line(&mut app, "different task now");
    submit_prompt_without_checkpoint(&mut app, &transport).expect("submit after cancel");

    let frame = req_rx.try_recv().expect("a request after the cancel");
    assert_eq!(
        frame["method"],
        json!("session/prompt"),
        "a post-cancel submit must start a NEW turn, not steer the cancelled one"
    );
    assert!(
        app.pending_steering.is_empty(),
        "a post-cancel submit must not register a steering row"
    );
    assert!(
        app.active_prompt_id.is_some(),
        "the new prompt becomes the active turn"
    );
}

#[test]
fn each_new_turn_publishes_its_own_prompt_as_the_pipeline_task() {
    // bc#9204. The pipeline reads a turn's message from
    // `runtime.pipeline_input.task`. The TUI never published it, so every turn
    // after a session's first reached Harn with a blank message, Harn recorded
    // no user turn, and the model resumed the previous task. The falsifier is
    // the projected task on the second turn: the first prompt, or nothing,
    // means the second prompt never reached the model.
    use burin_tui_protocol::{HostResponder, HostResponse};
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let responder = burin_tui_host::BurinHostResponder::new("/burin-test/nonexistent-worktree");
    let mut app = App::new_with_project_root("/burin-test/nonexistent-worktree");
    app.host_session_controls = responder.session_controls();
    app.session_id = Some("sess-1".into());
    let pipeline_task = |responder: &burin_tui_host::BurinHostResponder| match responder.respond(
        "host/call",
        &json!({ "name": "runtime.pipeline_input", "args": {} }),
    ) {
        HostResponse::Ok(input) => input["task"].clone(),
        other => panic!("runtime.pipeline_input must answer, got {other:?}"),
    };

    type_line(&mut app, "first task");
    submit_prompt_without_checkpoint(&mut app, &transport).expect("first submit");
    assert_eq!(pipeline_task(&responder), json!("first task"));

    super::super::events::cancel_turn(&mut app, &transport).expect("end the first turn");
    type_line(&mut app, "second task");
    submit_prompt_without_checkpoint(&mut app, &transport).expect("second submit");

    let methods: Vec<serde_json::Value> = std::iter::from_fn(|| req_rx.try_recv().ok())
        .map(|frame| frame["method"].clone())
        .collect();
    assert_eq!(
        methods,
        vec![
            json!("session/prompt"),
            json!("session/cancel"),
            json!("session/prompt")
        ]
    );
    assert_eq!(
        pipeline_task(&responder),
        json!("second task"),
        "the second turn must carry its own prompt to the pipeline"
    );
}

#[test]
fn interrupt_delivery_steers_then_cancels_the_running_turn() {
    // "Deliver now" is a steer plus `session/cancel`: the steer survives the
    // cancel and opens the next turn. The falsifier is the frame order: a
    // cancel first, or no cancel, means the setting changed nothing.
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);
    app.mid_turn_delivery = burin_tui_util::session_config::MidTurnDelivery::Interrupt;

    type_line(&mut app, "stop reading and check the log");
    submit_prompt_without_checkpoint(&mut app, &transport).expect("submit during turn");

    let frame = req_rx.try_recv().expect("a delivery prompt");
    assert_eq!(frame["method"], json!("session/prompt"));
    assert_eq!(frame["params"]["delivery"], json!("steer"));
    let cancel = req_rx
        .try_recv()
        .expect("the cancel that makes it immediate");
    assert_eq!(cancel["method"], json!("session/cancel"));
    assert_eq!(
        app.active_prompt_id,
        Some(7),
        "the running turn ends on Harn's answer, not locally"
    );
}

#[test]
fn queue_delivery_sends_a_queue_prompt_harn_holds_for_the_next_turn() {
    // Harn owns the queue: the message goes out now, as `delivery: "queue"`,
    // and Harn starts a turn for it once the running one ends.
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root("/burin-test/nonexistent-worktree");
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);
    app.mid_turn_delivery = burin_tui_util::session_config::MidTurnDelivery::Queue;

    type_line(&mut app, "afterwards, update the changelog");
    submit_prompt_without_checkpoint(&mut app, &transport).expect("submit during turn");

    let frame = req_rx.try_recv().expect("a delivery prompt");
    assert_eq!(frame["method"], json!("session/prompt"));
    assert_eq!(frame["params"]["delivery"], json!("queue"));
    assert!(
        app.queued_prompts.is_empty(),
        "the client holds nothing back"
    );
    assert_eq!(app.pending_steering.len(), 1);
    assert_eq!(app.active_prompt_id, Some(7));
    assert_eq!(
        user_message_texts(&app),
        vec!["afterwards, update the changelog".to_string()]
    );
}

#[test]
fn cancelling_a_turn_withdraws_pending_messages_before_the_cancel() {
    // Stop means stop. A message Harn still holds survives `session/cancel`
    // and would open the next turn, so it is withdrawn first.
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root("/burin-test/nonexistent-worktree");
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);
    app.mid_turn_delivery = burin_tui_util::session_config::MidTurnDelivery::Queue;

    type_line(&mut app, "then deploy it");
    submit_prompt_without_checkpoint(&mut app, &transport).expect("queue during turn");
    let request_id = req_rx.try_recv().expect("a delivery prompt")["id"]
        .as_u64()
        .expect("numeric request id");

    super::super::events::cancel_turn(&mut app, &transport).expect("cancel turn");
    let methods: Vec<serde_json::Value> = std::iter::from_fn(|| req_rx.try_recv().ok())
        .map(|frame| frame["method"].clone())
        .collect();
    assert_eq!(
        methods,
        vec![json!("$/cancel_request"), json!("session/cancel")],
        "the withdrawal goes out before the cancel"
    );
    assert!(app.pending_steering.is_empty());
    assert!(app.composer.is_empty());

    // Harn confirms the withdrawal; nothing is resent and no turn starts.
    assert!(!apply_render_event(&mut app, &withdrawn(request_id)));
    assert!(app.pending_steering.is_empty());
    assert!(!app.is_turn_active());
    assert!(
        req_rx.try_recv().is_err(),
        "a withdrawn message is not resent"
    );
    assert_eq!(app.composer.text(), "then deploy it");
    assert!(user_message_texts(&app).is_empty());
}

#[test]
fn a_stop_puts_waiting_messages_back_with_everything_attached() {
    let project = super::canonical_tempdir().unwrap();
    std::fs::write(project.path().join("notes.txt"), "remember the tests").unwrap();
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(project.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);

    type_line(&mut app, "first @no");
    let mention = app.composer.active_mention().expect("a mention");
    let notes = project.path().join("notes.txt");
    app.composer.insert_file_mention(
        mention.span,
        "notes.txt",
        notes.to_string_lossy(),
        false,
        None,
    );
    app.composer.insert_str_with_threshold("one\ntwo\nthree", 2);
    app.composer
        .attach_image("image/png", "AAAA", 3, "clipboard");
    submit_prompt_without_checkpoint(&mut app, &transport).expect("steer during turn");
    let sent = req_rx.try_recv().expect("a delivery prompt")["params"]["prompt"].clone();
    assert_eq!(sent.as_array().map(Vec::len), Some(4), "{sent}");

    super::super::events::cancel_turn(&mut app, &transport).expect("cancel turn");
    while req_rx.try_recv().is_ok() {}
    // An engine that goes away without an answer does not take it along.
    apply_render_event(&mut app, &RenderEvent::EngineExited { reason: None });
    app.active_prompt_id = Some(8);
    submit_prompt_without_checkpoint(&mut app, &transport).expect("send it again");
    let again = req_rx.try_recv().expect("a prompt")["params"]["prompt"].clone();
    assert_eq!(again, sent);
}

/// A stop with two waiting messages, the second with an image, and a draft
/// with another one.
fn stop_with_two_waiting() -> (App, [u64; 2]) {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root("/burin-test/nonexistent-worktree");
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);
    let ids = ["one", "two"].map(|text| {
        type_line(&mut app, text);
        if text == "two" {
            app.composer.attach_image("image/png", "VFdP", 3, "two.png");
        }
        submit_prompt_without_checkpoint(&mut app, &transport).expect("steer during turn");
        let id = req_rx.try_recv().expect("a delivery prompt")["id"].as_u64();
        id.expect("numeric request id")
    });
    type_line(&mut app, "draft");
    app.composer
        .attach_image("image/png", "RFJBRlQ=", 5, "draft.png");
    super::super::events::cancel_turn(&mut app, &transport).expect("cancel turn");
    assert_eq!(app.composer.text(), "draft", "Harn has not answered yet");
    // A second stop, here through the other way to stop, changes nothing.
    app.interrupt_in_flight(&transport).expect("stop again");
    let withdrawals = std::iter::from_fn(|| req_rx.try_recv().ok())
        .filter(|frame| frame["method"] == "$/cancel_request");
    assert_eq!(withdrawals.count(), 2);
    (app, ids)
}

#[test]
fn stopped_messages_keep_their_order_however_harn_answers() {
    let refused = |id: u64| RenderEvent::Error {
        id: json!(id),
        code: -32000,
        message: "busy".into(),
        data: None,
    };
    for first_answer in [withdrawn as fn(u64) -> RenderEvent, refused] {
        let (mut app, [one, two]) = stop_with_two_waiting();
        apply_render_event(&mut app, &first_answer(two));
        assert_eq!(app.composer.text(), "draft", "one answer is still missing");
        apply_render_event(&mut app, &withdrawn(one));
        assert_eq!(app.composer.text(), "one\n\ntwo\n\ndraft");
        let images = app.composer.images().iter();
        let images: Vec<_> = images.map(|image| image.data_base64.as_str()).collect();
        assert_eq!(images, ["VFdP", "RFJBRlQ="]);
        assert!(user_message_texts(&app).is_empty());
        apply_render_event(&mut app, &withdrawn(one));
        assert_eq!(app.composer.text(), "one\n\ntwo\n\ndraft");
    }
}

#[test]
fn a_message_the_agent_already_has_does_not_come_back() {
    let (mut app, [one, two]) = stop_with_two_waiting();
    apply_render_event(&mut app, &withdrawn(one));
    apply_render_event(&mut app, &inserted(two));
    assert_eq!(app.composer.text(), "one\n\ndraft");
    assert_eq!(app.composer.images().len(), 1, "the draft's own");
    assert_eq!(user_message_texts(&app), ["two"]);

    let (mut app, [one, two]) = stop_with_two_waiting();
    apply_render_event(&mut app, &inserted(one));
    apply_render_event(&mut app, &inserted(two));
    assert_eq!(app.composer.text(), "draft");
    assert_eq!(user_message_texts(&app), ["one", "two"]);
}

#[test]
fn a_replacement_comes_back_even_when_the_agent_has_the_old_message() {
    for (agent_has_it, in_chat) in [(true, 1), (false, 0)] {
        let (transport, mut req_rx) = ChannelTransport::for_test();
        let mut app = App::new();
        app.session_id = Some("sess-1".into());
        app.active_prompt_id = Some(7);
        type_line(&mut app, "use the old file");
        submit_prompt_without_checkpoint(&mut app, &transport).expect("steer during turn");
        let sent = req_rx.try_recv().expect("a delivery prompt");
        let id = sent["id"].as_u64().expect("numeric request id");
        app.replace_pending_prompt(&transport, None, "use the new file")
            .expect("replace");
        super::super::events::cancel_turn(&mut app, &transport).expect("cancel turn");
        let answer = if agent_has_it { inserted } else { withdrawn };
        apply_render_event(&mut app, &answer(id));
        assert_eq!(app.composer.text(), "use the new file");
        assert_eq!(user_message_texts(&app).len(), in_chat);
    }
}

/// An accepted steer must leave a durable, classified mark on the timeline.
///
/// The pending-steering widget is per-turn state and is cleared the moment the
/// turn ends, so without this row a transcript read afterwards says the agent
/// ran uninterrupted when it did not. The row is coded so it survives every
/// density, and it does not repeat the steer's words: the user message above
/// it already owns those.
#[test]
fn an_accepted_steer_writes_one_coded_timeline_row_that_outlives_the_turn() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);

    type_line(&mut app, "focus the failing php assertion");
    submit_prompt_without_checkpoint(&mut app, &transport).expect("submit during turn");
    let frame = req_rx.try_recv().expect("a delivery prompt");
    let request_id = frame["id"].as_u64().expect("numeric request id");

    let steer_rows = |app: &App| -> Vec<String> {
        app.timeline
            .iter()
            .filter_map(|item| match &item.kind {
                burin_tui_state::TimelineKind::Notice(notice) => Some(notice),
                _ => None,
            })
            .filter(|notice| {
                notice.code.as_deref() == Some(burin_tui_state::BURIN_STEER_ACCEPTED_CODE)
            })
            .map(|notice| notice.text.clone())
            .collect()
    };

    assert!(
        steer_rows(&app).is_empty(),
        "a submitted-but-undelivered steer has not been taken up yet"
    );

    apply_render_event(&mut app, &inserted(request_id));

    let rows = steer_rows(&app);
    assert_eq!(
        rows.len(),
        1,
        "exactly one row per accepted steer: {rows:?}"
    );
    assert!(
        !rows[0].contains("php assertion"),
        "the row must not repeat the steer's words; the user message owns them"
    );
    assert!(
        burin_tui_state::classify(&burin_tui_state::Notice {
            text: rows[0].clone(),
            level: burin_tui_state::NoticeLevel::Info,
            code: Some(burin_tui_state::BURIN_STEER_ACCEPTED_CODE.to_string()),
        })
        .is_visible_at(burin_tui_state::TranscriptDensity::Minimal),
        "an accepted steer must survive the quietest density"
    );

    // A duplicate response for the same delivery must not double the row.
    apply_render_event(&mut app, &inserted(request_id));
    assert_eq!(
        steer_rows(&app).len(),
        1,
        "a repeated response must not re-announce"
    );

    // Turn end clears the widget; the transcript row is the durable record.
    assert!(apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(7),
            result: json!({ "stopReason": "end_turn" }),
        },
    ));
    assert!(app.pending_steering.is_empty());
    assert_eq!(
        steer_rows(&app).len(),
        1,
        "the steer must still be readable after the turn that took it up"
    );
}

/// Dogfood 2026-09-01 finding 6b: the first prompt of a session must survive
/// the engine's startup race.
///
/// The composer is emptied by `actions::submit` before the session check is
/// reached, so a submit that returns early there destroys the message outright.
/// The falsifier is the transcript echo plus the queue depth: on the shipped
/// behaviour both are empty and the typed line exists nowhere in the process.
#[test]
fn a_prompt_typed_before_the_session_opens_is_held_not_destroyed() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root("/burin-test/nonexistent-worktree");
    // The engine has not answered `session/new` yet.
    assert!(app.session_id.is_none());

    type_line(&mut app, "start by reading the release runbook");
    submit_prompt_without_checkpoint(&mut app, &transport).expect("submit before the session");

    assert!(
        req_rx.try_recv().is_err(),
        "there is no session to address, so nothing may go on the wire"
    );
    assert_eq!(
        app.queued_prompts.len(),
        1,
        "the prompt must be held, not dropped"
    );
    assert_eq!(
        user_message_texts(&app),
        vec!["start by reading the release runbook".to_string()],
        "the user must see their own message immediately; the composer no longer holds it"
    );

    // The drain must not consume the prompt while there is still no session:
    // doing so parks it again and echoes it a second time.
    assert!(!app
        .request_queued_prompt_delivery(&transport)
        .expect("no delivery without a session"));
    assert_eq!(app.queued_prompts.len(), 1);
    assert_eq!(user_message_texts(&app).len(), 1);

    // The engine finishes starting.
    app.session_id = Some("sess-1".into());
    assert!(app
        .request_queued_prompt_delivery(&transport)
        .expect("delivery once the session exists"));
    let frame = req_rx.try_recv().expect("a session/prompt request");
    assert_eq!(frame["method"], json!("session/prompt"));
    assert_eq!(frame["params"]["sessionId"], json!("sess-1"));
    assert!(app.queued_prompts.is_empty());
    assert!(app.active_prompt_id.is_some());
    assert_eq!(
        user_message_texts(&app).len(),
        1,
        "the held message was already echoed; delivering it must not double-render"
    );
}

fn steer_then_end_turn(app: &mut App, transport: &ChannelTransport, line: &str) -> u64 {
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);
    type_line(app, line);
    submit_prompt_without_checkpoint(app, transport).expect("submit during turn");
    apply_render_event(
        app,
        &RenderEvent::Response {
            id: json!(7),
            result: json!({ "stopReason": "end_turn" }),
        },
    );
    assert!(!app.is_turn_active());
    app.pending_steering
        .first()
        .map(|row| row.request_id)
        .expect("an unanswered steer outlives its turn")
}

#[test]
fn a_steer_the_turn_ended_before_taking_opens_a_harn_turn_on_the_submit_path() {
    // Harn opens a turn for a steer no turn took. The client must run it like
    // a submitted turn: busy, with the steer as the pipeline's task (bc#9204),
    // and settle it on Harn's idle update since no request of ours spans it.
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root("/burin-test/nonexistent-worktree");
    let request_id = steer_then_end_turn(&mut app, &transport, "now run the recovery control");
    let delivery = req_rx.try_recv().expect("a delivery prompt");
    assert!(app.pending_steering[0].turn_ended);

    assert!(!apply_render_event(
        &mut app,
        &turn_state(HarnTurnState::Running)
    ));
    assert!(app.is_turn_active(), "Harn's turn holds the session");
    assert_eq!(
        app.host_session_controls.turn_task(),
        "now run the recovery control",
        "the opened turn's task is the steer, not the previous prompt"
    );
    assert_eq!(
        app.host_session_controls.turn_message_id().as_deref(),
        delivery["params"]["messageId"].as_str()
    );

    apply_render_event(&mut app, &inserted(request_id));
    assert_eq!(
        app.pending_steering[0].status,
        PendingSteeringStatus::Accepted
    );

    assert!(
        apply_render_event(
            &mut app,
            &turn_state(HarnTurnState::Idle {
                result: json!({ "stopReason": "end_turn" }),
            }),
        ),
        "the idle update settles the turn"
    );
    assert!(!app.is_turn_active());
    assert!(app.pending_steering.is_empty());
    assert!(
        req_rx.try_recv().is_err(),
        "the client resends nothing: Harn already ran it"
    );
}

#[test]
fn a_harn_turn_whose_message_never_got_in_ends_on_the_openers_answer() {
    // Harn answers the opener with the turn's result, and sends no idle
    // update, when its turn ended before inserting the message. Waiting for
    // the idle update would leave the session busy forever.
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root("/burin-test/nonexistent-worktree");
    let request_id = steer_then_end_turn(&mut app, &transport, "now run the recovery control");
    let _delivery = req_rx.try_recv().expect("a delivery prompt");
    apply_render_event(&mut app, &turn_state(HarnTurnState::Running));
    assert!(app.is_turn_active());

    assert!(apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(request_id),
            result: json!({ "stopReason": "cancelled" }),
        },
    ));
    assert!(!app.is_turn_active());
}

#[test]
fn a_turn_state_for_a_turn_this_client_runs_does_not_restart_it() {
    // Our own prompt's turn is reported by its response; a stray running
    // update must not reset the turn under it.
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root("/burin-test/nonexistent-worktree");
    app.session_id = Some("sess-1".into());
    type_line(&mut app, "start the task");
    submit_prompt_without_checkpoint(&mut app, &transport).expect("submit when idle");
    let active = app.active_prompt_id;

    apply_render_event(&mut app, &turn_state(HarnTurnState::Running));
    assert_eq!(app.active_prompt_id, active);
    assert!(
        !apply_render_event(
            &mut app,
            &turn_state(HarnTurnState::Idle {
                result: json!({ "stopReason": "end_turn" }),
            }),
        ),
        "an idle update does not settle a turn our request spans"
    );
    assert!(app.is_turn_active());
}

#[test]
fn withdraw_and_replace_act_on_the_pending_message_by_id() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);
    type_line(&mut app, "use the old file");
    submit_prompt_without_checkpoint(&mut app, &transport).expect("submit during turn");
    let first = req_rx.try_recv().expect("a delivery prompt");
    let message_id = app.pending_steering[0].message_id.clone();

    app.replace_pending_prompt(&transport, Some(&message_id[..8]), "use the new file")
        .expect("replace");
    let withdrawal = req_rx.try_recv().expect("a withdrawal");
    assert_eq!(withdrawal["method"], json!("$/cancel_request"));
    assert_eq!(withdrawal["params"]["requestId"], first["id"]);

    // Harn confirms; the new text goes out under the same id.
    apply_render_event(&mut app, &withdrawn(first["id"].as_u64().unwrap()));
    assert!(app
        .request_queued_prompt_resends(&transport)
        .expect("resend"));
    let resent = req_rx.try_recv().expect("the replacement");
    assert_eq!(resent["method"], json!("session/prompt"));
    assert_eq!(resent["params"]["messageId"], json!(message_id));
    assert_eq!(
        resent["params"]["prompt"][0]["text"],
        json!("use the new file")
    );
    assert_eq!(app.pending_steering.len(), 1);
    assert_eq!(app.pending_steering[0].text, "use the new file");
    assert_eq!(user_message_texts(&app), vec!["use the new file"]);

    app.withdraw_pending_prompt(&transport, None)
        .expect("withdraw latest");
    let withdrawal = req_rx.try_recv().expect("a withdrawal");
    assert_eq!(withdrawal["params"]["requestId"], resent["id"]);
    apply_render_event(&mut app, &withdrawn(resent["id"].as_u64().unwrap()));
    assert!(app.pending_steering.is_empty(), "the withdrawn row is gone");
}

#[test]
fn failed_replacement_send_preserves_the_failed_and_later_messages_for_retry() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);
    for text in ["first old text", "second old text"] {
        type_line(&mut app, text);
        submit_prompt_without_checkpoint(&mut app, &transport).unwrap();
        let request = req_rx.try_recv().unwrap();
        let message_id = request["params"]["messageId"].as_str().unwrap();
        app.replace_pending_prompt(&transport, Some(message_id), &format!("replace {text}"))
            .unwrap();
        assert_eq!(req_rx.try_recv().unwrap()["method"], "$/cancel_request");
        apply_render_event(&mut app, &withdrawn(request["id"].as_u64().unwrap()));
    }
    let queued = app.queued_prompt_resends.clone();
    assert_eq!(queued.len(), 2, "both withdrawals reached the resend queue");
    drop(req_rx);
    assert!(app.request_queued_prompt_resends(&transport).is_err());
    assert_eq!(app.queued_prompt_resends, queued);
    assert!(
        app.prompt_deliveries.is_empty(),
        "the failed send was not registered"
    );

    let (retry, mut requests) = ChannelTransport::for_test();
    assert!(app.request_queued_prompt_resends(&retry).unwrap());
    assert!(app.queued_prompt_resends.is_empty());
    for replacement in queued {
        let request = requests.try_recv().unwrap();
        assert_eq!(request["params"]["messageId"], replacement.message_id);
        assert_eq!(request["params"]["prompt"][0]["text"], replacement.text);
        assert!(app.pending_steering.iter().any(|row| {
            row.message_id == replacement.message_id
                && row.request_id == request["id"].as_u64().unwrap()
                && row.text == replacement.text
                && row.status == PendingSteeringStatus::Queued
        }));
    }
    assert!(
        requests.try_recv().is_err(),
        "each replacement was sent once"
    );
}
