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
