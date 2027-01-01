//! Dogfood 2026-09-01 item 7: the time a user spends on an approval card is
//! folded out of the tool row's shown duration.

use super::super::actions::confirm_modal;
use super::super::runtime::handle_frame;
use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_engine::RenderEvent;
use burin_tui_state::ToolStatus;
use serde_json::json;

#[test]
fn approval_card_time_is_stamped_on_the_tool_row_and_closed_by_the_answer() {
    // Dogfood #7: Harn announces the call (pending -> in_progress) BEFORE it
    // asks permission, so the row's action clock is already running when the
    // card opens. Parking the card must open an approval wait on that row and
    // answering it (here: Enter on the highlighted option) must close it so the
    // shown duration excludes the user's deliberation.
    let dir = crate::core::tests::canonical_tempdir().expect("isolated approval policy root");
    let _env = burin_tui_util::test_env::permission_policy(
        &dir.path().join("user-permission-policy.json"),
        &dir.path().join("workspace-trust.json"),
    );
    let project_root = dir.path().to_string_lossy().into_owned();
    burin_tui_permissions::permission_policy::record_workspace_trust(
        &project_root,
        burin_tui_permissions::permission_policy::TrustDecision::Trust,
        "2026-09-03T00:00:00Z",
    )
    .expect("trust isolated approval workspace");

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let responder = burin_tui_engine::LocalHostResponder::new();
    let mut app = App::new_with_project_root(project_root);
    app.active_prompt_id = Some(5);
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCall {
            session_id: "s1".into(),
            tool_call_id: "t1".into(),
            tool_name: "run".into(),
            raw_input: Some(json!({ "command": "git status" })),
        },
    );
    let row = app.timeline.tool_call("t1").expect("row began");
    assert_eq!(row.status, ToolStatus::Running);
    assert!(row.approval_wait_started_at.is_none());

    let frame = json!({
        "jsonrpc": "2.0",
        "id": 12,
        "method": "session/request_permission",
        "params": permission_params("hitl_approval_s1_1", "t1", "run", json!({ "command": "git status" }))
    })
    .to_string();
    handle_frame(&mut app, &transport, &responder, true, &frame, &mut |_| {
        Ok(())
    })
    .expect("frame");
    assert!(app.approval.is_some(), "card parked");
    assert!(
        app.timeline
            .tool_call("t1")
            .expect("row")
            .approval_wait_started_at
            .is_some(),
        "parking the card opens the row's approval wait"
    );

    confirm_modal(&mut app, &transport).expect("answer");
    req_rx.try_recv().expect("permission reply on the wire");
    let row = app.timeline.tool_call("t1").expect("row");
    assert!(
        row.approval_wait_started_at.is_none(),
        "answering the card closes the wait"
    );
    assert!(app.approval.is_none());
}

#[test]
fn dismissing_or_cancelling_an_approval_card_closes_the_row_wait_too() {
    let dir = crate::core::tests::canonical_tempdir().expect("isolated approval policy root");
    let _env = burin_tui_util::test_env::permission_policy(
        &dir.path().join("user-permission-policy.json"),
        &dir.path().join("workspace-trust.json"),
    );
    let project_root = dir.path().to_string_lossy().into_owned();
    burin_tui_permissions::permission_policy::record_workspace_trust(
        &project_root,
        burin_tui_permissions::permission_policy::TrustDecision::Trust,
        "2026-09-03T00:00:00Z",
    )
    .expect("trust isolated approval workspace");

    let (transport, _req_rx) = ChannelTransport::for_test();
    let responder = burin_tui_engine::LocalHostResponder::new();
    let mut app = App::new_with_project_root(project_root);
    app.active_prompt_id = Some(5);
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCall {
            session_id: "s1".into(),
            tool_call_id: "t1".into(),
            tool_name: "run".into(),
            raw_input: None,
        },
    );
    let frame = json!({
        "jsonrpc": "2.0",
        "id": 12,
        "method": "session/request_permission",
        "params": permission_params("hitl_approval_s1_1", "t1", "run", json!({ "command": "ls" }))
    })
    .to_string();
    handle_frame(&mut app, &transport, &responder, true, &frame, &mut |_| {
        Ok(())
    })
    .expect("frame");
    assert!(app.approval.is_some(), "card parked before cancellation");
    assert!(app
        .timeline
        .tool_call("t1")
        .unwrap()
        .approval_wait_started_at
        .is_some());

    app.answer_pending_approval_cancelled(&transport)
        .expect("cancelled reply");
    assert!(
        app.timeline
            .tool_call("t1")
            .unwrap()
            .approval_wait_started_at
            .is_none(),
        "a cancelled card closes the wait like an answered one"
    );
}

/// Two requests in a row, as parallel work sends them.
fn two_requests(app: &mut App, transport: &ChannelTransport) {
    let responder = burin_tui_engine::LocalHostResponder::new();
    app.session_id = Some("s1".into());
    app.active_prompt_id = Some(5);
    for (id, call, path) in [(21, "t1", "a.rs"), (22, "t2", "b.rs")] {
        let frame = json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": "session/request_permission",
            "params": permission_params(call, call, "edit", json!({ "path": path }))
        })
        .to_string();
        handle_frame(app, transport, &responder, true, &frame, &mut |_| Ok(())).expect("frame");
    }
}

#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn each_request_gets_its_card_and_ignores_keys_typed_before_it() {
    use crate::core::runtime::{run_core, AppInput};
    use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
    use tokio::sync::mpsc::unbounded_channel;

    for (draft, message) in [("", ""), ("half a ", "half a m3n")] {
        let (transport, mut replies) = ChannelTransport::for_test();
        let mut app = App::new();
        app.composer.insert_str(draft);
        two_requests(&mut app, &transport);

        let (keys, key_rx) = unbounded_channel::<AppInput>();
        let (frames, mut frame_rx) = unbounded_channel::<String>();
        let mut frames = Some(frames);
        let mut shown = Vec::new();
        let mut wrote_on = false;
        let press = |keys: &tokio::sync::mpsc::UnboundedSender<AppInput>, code, modifiers| {
            let _ = keys.send(AppInput::Key(KeyEvent::new(code, modifiers)));
        };
        tokio::time::timeout(
            std::time::Duration::from_secs(5),
            run_core(
                &mut app,
                &transport,
                key_rx,
                &mut frame_rx,
                &burin_tui_input::KeyMap::defaults(),
                &burin_tui_engine::LocalHostResponder::new(),
                |app| {
                    match app.approval.as_ref().map(|card| card.wire_id.clone()) {
                        Some(id) if shown.last() != Some(&id) => {
                            shown.push(id);
                            // Meant for a message; on the card, Enter would allow.
                            if shown.len() == 1 {
                                press(&keys, KeyCode::Char('m'), KeyModifiers::NONE);
                                press(&keys, KeyCode::Char('3'), KeyModifiers::NONE);
                            }
                            press(&keys, KeyCode::Enter, KeyModifiers::NONE);
                            if shown.len() == 2 {
                                press(&keys, KeyCode::Esc, KeyModifiers::NONE);
                                return Ok(());
                            }
                            // Reject, twice in one burst and into the next card.
                            let keys = keys.clone();
                            tokio::spawn(async move {
                                tokio::time::sleep(std::time::Duration::from_millis(500)).await;
                                press(&keys, KeyCode::Char('n'), KeyModifiers::CONTROL);
                                press(&keys, KeyCode::Char('n'), KeyModifiers::CONTROL);
                                press(&keys, KeyCode::Char('n'), KeyModifiers::NONE);
                            });
                        }
                        Some(id) => {
                            wrote_on |= id == json!(21) && app.composer.text() == "half a m3";
                        }
                        None => drop(frames.take()),
                    }
                    Ok(())
                },
            ),
        )
        .await
        .expect("loop exits")
        .expect("run core");

        assert_eq!(shown, [json!(21), json!(22)], "each request gets its card");
        for (id, field, answer) in [
            (21, "optionId", "reject-token"),
            (22, "outcome", "cancelled"),
        ] {
            let reply = replies.try_recv().expect("every request is answered");
            assert_eq!(reply["id"], json!(id));
            assert_eq!(reply["result"]["outcome"][field], json!(answer));
        }
        assert_eq!(wrote_on, !draft.is_empty(), "the card stays open meanwhile");
        assert_eq!(
            app.composer.text(),
            message,
            "only a message already begun takes letters"
        );
    }
}

#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn a_waiting_request_is_refused_once_its_turn_or_chat_is_gone() {
    use crate::core::runtime::{run_core, AppInput};
    for chat_changed in [false, true] {
        let (transport, mut replies) = ChannelTransport::for_test();
        let mut app = App::new();
        two_requests(&mut app, &transport);
        if chat_changed {
            app.adopt_loaded_session_snapshot("s2", &json!({}));
        } else {
            app.approval = None;
            app.active_prompt_id = None;
        }

        let (_keys, key_rx) = tokio::sync::mpsc::unbounded_channel::<AppInput>();
        let (frames, mut frame_rx) = tokio::sync::mpsc::unbounded_channel::<String>();
        drop(frames);
        let mut asked = false;
        run_core(
            &mut app,
            &transport,
            key_rx,
            &mut frame_rx,
            &burin_tui_input::KeyMap::defaults(),
            &burin_tui_engine::LocalHostResponder::new(),
            |app| {
                asked |= app.approval.is_some();
                Ok(())
            },
        )
        .await
        .expect("run core");

        assert!(!asked, "no card for work that is over");
        let reply = replies.try_recv().expect("the waiting request is answered");
        assert_eq!(reply["id"], json!(22));
        assert_eq!(reply["result"]["outcome"]["outcome"], json!("cancelled"));
    }
}

#[test]
fn stopping_refuses_the_open_card_and_the_waiting_request() {
    let (transport, mut replies) = ChannelTransport::for_test();
    let mut app = App::new();
    two_requests(&mut app, &transport);

    app.interrupt_in_flight(&transport).expect("stop");

    for id in [21, 22] {
        let reply = replies.try_recv().expect("every request is answered");
        assert_eq!(reply["id"], json!(id));
        assert_eq!(reply["result"]["outcome"]["outcome"], json!("cancelled"));
    }
    assert!(app.approval.is_none());
}
