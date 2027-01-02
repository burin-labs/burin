//! Regression tests for the lifecycle-command race/ordering hardening.
//!
//! These pin the "battle plan meets reality" sequences: `/compact` then
//! `/clear`, `/clear` mid-stream, `/quit` mid-turn, and `/cancel` / `/clear`
//! while a tool is blocked on an approval. Each asserts the coherent
//! order-of-operations — in-flight work is stood down *before* the view is torn
//! down, and a blocked permission waiter is always answered (never dropped).

use super::super::actions::dismiss_modal;
use super::super::events::cancel_turn;
use super::super::runtime::handle_frame;
use super::*;
use burin_tui_render::ApprovalRequest;
use burin_tui_state::{AgentStatus, MessageRole};

use super::super::{
    run_core, run_quit_exit, run_until_force_quit, AppInput, QuitExit, QUITTING_NOTICE,
    QUIT_EXIT_BUDGET,
};

#[test]
fn clear_opens_a_fresh_session_before_sending_more_work() {
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("old-session".into());
    app.workspace_checkpoint_on_new = true;
    burin_tui_util::workspace_trust::declare_trusted_for_run(&app.project_root);
    app.timeline
        .append_message(MessageRole::User, "old message");
    run_command(&mut app, &transport, "/clear").unwrap();
    assert_eq!(app.timeline.messages().count(), 0);
    let request = requests
        .try_recv()
        .expect("clear must request a new session");
    assert_eq!(request["method"], json!("session/new"));
    assert_eq!(request["params"]["workspaceCheckpoint"], true);
    app.submit_text(&transport, "new task").unwrap();
    assert_eq!(app.queued_prompts.len(), 1);
    assert!(
        requests.try_recv().is_err(),
        "no prompt may go to the old session"
    );
}

#[test]
fn clear_queues_for_the_new_session_and_preserves_selection() {
    let project = canonical_tempdir().unwrap();
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(project.path().to_string_lossy().into_owned());
    app.session_id = Some("old-session".into());
    app.session_allowed_tools.insert("run".into());
    app.session_denied_tools.insert("edit".into());
    app.host_session_controls.set_selected_model_policy(
        "anthropic",
        "claude-haiku-5-5",
        None,
        None,
        Some("high"),
    );
    app.runtime.set_mode(burin_tui_state::AgentMode::Ask);
    run_command(&mut app, &transport, "/clear").unwrap();
    let new = requests.try_recv().unwrap();
    app.submit_text(&transport, "new task").unwrap();
    assert!(requests.try_recv().is_err());
    let responder = burin_tui_engine::LocalHostResponder;
    let reply = |app: &mut App, id: &Value, result: Value| {
        let frame = json!({"jsonrpc":"2.0", "id":id, "result":result}).to_string();
        handle_frame(app, &transport, &responder, false, &frame, &mut |_| Ok(())).unwrap();
    };
    reply(&mut app, &new["id"], json!({"sessionId":"new-session"}));
    let model = requests.try_recv().unwrap();
    assert_eq!(model["method"], "session/set_config_option");
    assert_eq!(model["params"]["sessionId"], "new-session");
    assert_eq!(model["params"]["configId"], "model");
    reply(&mut app, &model["id"], json!({}));
    let effort = requests.try_recv().unwrap();
    assert_eq!(effort["params"]["configId"], "thought_level");
    assert_eq!(effort["params"]["value"], "high");
    reply(&mut app, &effort["id"], json!({}));
    let mode = requests.try_recv().unwrap();
    assert_eq!(mode["method"], "session/set_mode");
    assert_eq!(mode["params"]["modeId"], "code");
    reply(&mut app, &mode["id"], json!({}));
    let frames: Vec<_> = std::iter::from_fn(|| requests.try_recv().ok()).collect();
    let prompt = frames
        .iter()
        .find(|frame| frame["method"] == "session/prompt")
        .unwrap_or_else(|| panic!("the new session receives the queued task: {frames:?}; session={:?}, queued={:?}, reset={}, goal={}, inputs={}, turn={}", app.session_id, app.queued_prompts, app.pending_session_reset.is_some(), app.session_goal_clear_pending_or_failed(), app.input_sync_pending_or_failed(), app.turn_in_flight()));
    assert_eq!(prompt["method"], "session/prompt");
    assert_eq!(prompt["params"]["sessionId"], "new-session");
    assert_eq!(app.session_id.as_deref(), Some("new-session"));
    assert!(app.session_allowed_tools.is_empty());
    assert!(app.session_denied_tools.is_empty());
    assert_eq!(app.runtime.mode(), burin_tui_state::AgentMode::Ask);
    assert!(app
        .timeline
        .messages()
        .any(|message| message.text.contains("new task")));
}

#[test]
fn failed_new_session_keeps_the_queued_message_for_retry() {
    let project = canonical_tempdir().unwrap();
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(project.path().to_string_lossy().into_owned());
    app.session_id = Some("old-session".into());
    run_command(&mut app, &transport, "/clear").unwrap();
    let new = requests.try_recv().unwrap();
    app.submit_text(&transport, "keep this").unwrap();
    let frame =
        json!({"jsonrpc":"2.0", "id":new["id"], "error":{"code":-32603, "message":"not ready"}})
            .to_string();
    handle_frame(
        &mut app,
        &transport,
        &burin_tui_engine::LocalHostResponder,
        false,
        &frame,
        &mut |_| Ok(()),
    )
    .unwrap();
    assert_eq!(app.session_id.as_deref(), Some("old-session"));
    assert_eq!(app.queued_prompts.len(), 1);
    assert!(!app.request_queued_prompt_delivery(&transport).unwrap());
    assert!(requests.try_recv().is_err());
    run_command(&mut app, &transport, "/clear").unwrap();
    assert_eq!(app.queued_prompts.len(), 1);
    assert_eq!(requests.try_recv().unwrap()["method"], "session/new");
}

#[test]
fn clear_rejects_a_new_session_response_that_reuses_the_old_identity() {
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("old-session".into());
    run_command(&mut app, &transport, "/clear").unwrap();
    let new = requests.try_recv().unwrap();
    app.submit_text(&transport, "keep this").unwrap();
    let frame =
        json!({"jsonrpc":"2.0", "id":new["id"], "result":{"sessionId":"old-session"}}).to_string();
    handle_frame(
        &mut app,
        &transport,
        &burin_tui_engine::LocalHostResponder,
        false,
        &frame,
        &mut |_| Ok(()),
    )
    .unwrap();
    assert!(app.session_reset_failed());
    assert_eq!(app.queued_prompts.len(), 1);
    assert!(!app.request_queued_prompt_delivery(&transport).unwrap());
    assert!(requests.try_recv().is_err());
}

#[test]
fn engine_exit_during_clear_cannot_release_a_queued_message() {
    let (transport, _requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("old-session".into());
    run_command(&mut app, &transport, "/clear").unwrap();
    app.submit_text(&transport, "keep this").unwrap();
    super::super::events::apply_render_event(&mut app, &RenderEvent::EngineExited { reason: None });
    assert!(app.session_reset_failed());
    assert_eq!(app.queued_prompts.len(), 1);
    assert!(!app.request_queued_prompt_delivery(&transport).unwrap());
}

#[test]
fn clearing_discards_tasks_queued_for_the_previous_conversation() {
    use crate::core::SessionGoalClearState;
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("old-session".into());
    app.session_goal_clears
        .insert("old-session".into(), SessionGoalClearState::Running);
    app.submit_text(&transport, "old task").unwrap();
    assert_eq!(app.queued_prompts.len(), 1);
    let notice = run_command(&mut app, &transport, "/clear")
        .unwrap()
        .unwrap();
    assert!(app.queued_prompts.is_empty());
    assert!(notice.contains("Queued messages discarded: 1"));
    assert_eq!(requests.try_recv().unwrap()["method"], "session/new");
}

#[test]
fn clear_waits_for_the_stopped_turn_before_starting_queued_work() {
    let project = canonical_tempdir().unwrap();
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(project.path().to_string_lossy().into_owned());
    app.session_id = Some("old-session".into());
    app.active_prompt_id = Some(99);
    app.runtime.set_status(AgentStatus::Running);
    run_command(&mut app, &transport, "/clear").unwrap();
    assert_eq!(requests.try_recv().unwrap()["method"], "session/cancel");
    let new = requests.try_recv().unwrap();
    app.submit_text(&transport, "new task").unwrap();
    let responder = burin_tui_engine::LocalHostResponder;
    let reply = |app: &mut App, id: Value, result: Value| {
        let frame = json!({"jsonrpc":"2.0", "id":id, "result":result}).to_string();
        handle_frame(app, &transport, &responder, false, &frame, &mut |_| Ok(())).unwrap();
    };
    reply(
        &mut app,
        new["id"].clone(),
        json!({"sessionId":"new-session"}),
    );
    let mode = requests.try_recv().unwrap();
    assert_eq!(mode["method"], "session/set_mode");
    reply(&mut app, mode["id"].clone(), json!({}));
    assert_eq!(app.session_id.as_deref(), Some("old-session"));
    assert_eq!(app.queued_prompts.len(), 1);
    assert!(requests.try_recv().is_err(), "the old turn has not settled");
    reply(&mut app, json!(99), json!({"stopReason":"cancelled"}));
    let frames: Vec<_> = std::iter::from_fn(|| requests.try_recv().ok()).collect();
    let prompt = frames
        .iter()
        .find(|frame| frame["method"] == "session/prompt")
        .expect("queued task sent after stop");
    assert_eq!(prompt["params"]["sessionId"], "new-session");
}

#[test]
fn clearing_an_idle_session_stops_its_background_commands() {
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("s1".into());
    for raw in [
        r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"tool_call","toolCallId":"call_launch","title":"run","rawInput":{"command":"sleep 90"}}}}"#,
        r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_launch","title":"run","status":"completed","rawOutput":"Command running in background. Handle: h1","_meta":{"harn":{"data":{"command_status":"running","run_outcome":{"handle_id":"h1","command_status":"running"}}}}}}}"#,
    ] {
        super::super::events::apply_render_event(&mut app, &burin_tui_engine::decode_frame(raw));
    }
    assert!(app.background_commands.any_running());
    run_command(&mut app, &transport, "/clear").unwrap();
    let cancel = requests
        .try_recv()
        .expect("background work must be stopped");
    assert_eq!(cancel["method"], "session/cancel");
    assert_eq!(cancel["params"]["sessionId"], "s1");
    assert_eq!(requests.try_recv().unwrap()["method"], "session/new");
}

#[test]
fn clear_refused_while_a_session_loads_leaves_the_running_turn_alone() {
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("old-session".into());
    app.active_prompt_id = Some(7);
    app.runtime.set_status(AgentStatus::Running);
    app.timeline
        .append_message(MessageRole::User, "old message");
    app.pending_session_load = Some(crate::core::app::PendingSessionLoad {
        request_id: Some(3),
        session_id: "other".into(),
        label: "other".into(),
        buffered_events: Vec::new(),
        after_load_anchor: None,
        parent_session_id: None,
    });
    let refusal = run_command(&mut app, &transport, "/clear").unwrap_err();
    assert!(refusal.contains("finish loading"), "{refusal}");
    assert!(
        requests.try_recv().is_err(),
        "a refused clear must not cancel work or open a session"
    );
    assert_eq!(app.active_prompt_id, Some(7));
    assert_eq!(app.timeline.messages().count(), 1);
}

/// Clearing the visible conversation must not wait for the goal pipeline.
/// Hold a real child process open so the assertion does not depend on host speed.
#[cfg(unix)]
#[test]
fn clear_renders_while_session_goal_cleanup_is_blocked() {
    use std::os::unix::fs::PermissionsExt;
    use std::time::{Duration, Instant};

    let fixture = canonical_tempdir().unwrap();
    let ready = fixture.path().join("started");
    let release = fixture.path().join("release");
    let executable = fixture.path().join("harn");
    std::fs::write(
        &executable,
        format!(
            "#!/bin/sh\ntouch '{}'\nwhile [ ! -e '{}' ] && [ -d '{}' ]; do sleep 0.05; done\nprintf '{{}}\\n'\n",
            ready.display(),
            release.display(),
            fixture.path().display()
        ),
    )
    .unwrap();
    std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o755)).unwrap();
    let guard = burin_tui_util::test_env::EnvGuard::new(&["BURIN_HARN_BINARY"]);
    guard.set("BURIN_HARN_BINARY", &executable);
    let (tx, rx) = std::sync::mpsc::channel();
    let worker = std::thread::spawn(move || {
        let (transport, _requests) = ChannelTransport::for_test();
        let mut app = App::new();
        app.session_id = Some("sess-1".into());
        app.timeline
            .append_message(MessageRole::User, "old message");
        let result = run_command(&mut app, &transport, "/clear");
        tx.send((result, app.timeline.messages().count())).unwrap();
    });
    let deadline = Instant::now() + Duration::from_secs(10);
    while !ready.exists() && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(10));
    }
    let started = ready.exists();
    let completed = rx.recv_timeout(Duration::from_millis(300));
    std::fs::write(&release, b"release").unwrap();
    worker.join().unwrap();
    assert!(started, "the controlled goal-cleanup child must start");
    let (result, messages) = completed.expect("the UI must not wait for goal cleanup");
    assert!(result.is_ok());
    assert_eq!(messages, 0, "the old conversation is cleared immediately");
}

#[test]
fn pending_goal_reset_holds_messages_and_failure_requires_retry() {
    use crate::core::{BackgroundUpdate, SessionGoalClearState};
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.session_goal_clears
        .insert("sess-1".into(), SessionGoalClearState::Running);
    app.submit_text(&transport, "Start a new task").unwrap();
    assert_eq!(app.queued_prompts.len(), 1);
    assert!(!app.request_queued_prompt_delivery(&transport).unwrap());
    assert!(requests.try_recv().is_err());
    assert!(run_command(&mut app, &transport, "/goal set a different goal").is_err());

    super::super::runtime::handle_background_update(
        &mut app,
        &transport,
        BackgroundUpdate::SessionGoalCleared {
            session_id: "sess-1".into(),
            result: Err("cleanup failed".into()),
        },
    )
    .unwrap();
    assert!(app.ui.notice().unwrap().text.contains("Retry /clear"));
    assert!(!app.request_queued_prompt_delivery(&transport).unwrap());
    assert_eq!(app.queued_prompts.len(), 1);
    assert!(requests.try_recv().is_err());

    // Only the matching session's successful retry releases its queued task.
    app.session_goal_clears
        .insert("sess-1".into(), SessionGoalClearState::Running);
    super::super::runtime::handle_background_update(
        &mut app,
        &transport,
        BackgroundUpdate::SessionGoalCleared {
            session_id: "other-session".into(),
            result: Ok(()),
        },
    )
    .unwrap();
    assert!(!app.request_queued_prompt_delivery(&transport).unwrap());
    super::super::runtime::handle_background_update(
        &mut app,
        &transport,
        BackgroundUpdate::SessionGoalCleared {
            session_id: "sess-1".into(),
            result: Ok(()),
        },
    )
    .unwrap();
    assert!(
        app.queued_prompts.is_empty(),
        "completion automatically releases the waiting message"
    );
    assert_eq!(
        requests.try_recv().unwrap()["method"],
        json!("session/prompt")
    );
    assert!(requests.try_recv().is_err());
}

#[test]
fn stop_puts_back_messages_waiting_for_goal_reset() {
    use crate::core::SessionGoalClearState;
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.session_goal_clears
        .insert("sess-1".into(), SessionGoalClearState::Running);
    app.submit_text(&transport, "one").unwrap();
    app.submit_text(&transport, "two").unwrap();
    app.composer.set_text("draft");
    apply_action(&mut app, &transport, Action::CancelTurn).unwrap();
    assert!(app.queued_prompts.is_empty());
    assert_eq!(app.composer.text(), "one\n\ntwo\n\ndraft");
    assert_eq!(app.timeline.messages().count(), 0);
    app.apply_background_update(BackgroundUpdate::SessionGoalCleared {
        session_id: "sess-1".into(),
        result: Ok(()),
    });
    assert!(!app.request_queued_prompt_delivery(&transport).unwrap());
    assert!(requests.try_recv().is_err());
}

#[test]
fn retrying_a_failed_clear_keeps_the_waiting_message() {
    use crate::core::SessionGoalClearState;
    let directory = canonical_tempdir().unwrap();
    let (transport, _) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(directory.path().to_string_lossy().into_owned());
    app.session_id = Some("isolated-session".into());
    app.session_goal_clears
        .insert("isolated-session".into(), SessionGoalClearState::Failed);
    app.submit_text(&transport, "Keep my message").unwrap();
    run_command(&mut app, &transport, "/clear").unwrap();
    assert_eq!(app.queued_prompts.len(), 1);
    assert_eq!(app.queued_prompts[0].text, "Keep my message");
    assert_eq!(
        app.session_goal_clears.get("isolated-session"),
        Some(&SessionGoalClearState::Running)
    );
}

/// Park a normal (wire-backed) tool approval on the app, as if harn had just
/// asked `session/request_permission` mid-turn.
fn park_wire_approval(app: &mut App, wire_id: i64) {
    park_approval(
        app,
        ApprovalRequest::with_local_decision_options("hitl_x", "run", "rm -rf /tmp/x"),
        json!(wire_id),
    );
    app.runtime.set_status(AgentStatus::AwaitingApproval);
}

/// `/compact` followed by `/clear`: the mutation queues without sending ACP,
/// then lifecycle teardown discards it before wiping the view. The compaction
/// never resurrects the just-cleared session.
#[test]
fn compact_then_clear_is_coherent() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(9);
    app.timeline.append_message(MessageRole::User, "do work");
    app.timeline.begin_streaming();
    app.runtime.set_status(AgentStatus::Running);

    let queued = run_command(&mut app, &transport, "/compact")
        .expect("compact queues mid-turn")
        .expect("queue notice");
    assert_eq!(queued, "Queued /compact to run after this turn.");
    assert!(
        req_rx.try_recv().is_err(),
        "compact must not send ACP mid-turn"
    );

    // `/clear` now stands the turn down and wipes the view.
    let notice = run_command(&mut app, &transport, "/clear")
        .expect("clear ok")
        .expect("clear notice");
    assert_eq!(
        notice,
        "Cancelled the running turn. Cleared the conversation. Discarded queued /compact."
    );
    // The clear notified harn to cancel the in-flight turn exactly once.
    let cancel = req_rx.try_recv().expect("clear sends session/cancel");
    assert_eq!(cancel["method"], json!("session/cancel"));
    let fresh = req_rx.try_recv().expect("clear opens a fresh session");
    assert_eq!(fresh["method"], "session/new");
    assert!(req_rx.try_recv().is_err(), "no extra frames");

    // Coherent terminal state: no active prompt, idle, empty timeline.
    assert_eq!(app.active_prompt_id, None);
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
    assert!(!app.timeline.is_streaming());
    assert_eq!(app.timeline.messages().count(), 0);
}

/// A deferred conversation command waits for the matching terminal response,
/// then dispatches exactly once through the normal command path.
#[test]
fn compact_runs_after_the_terminal_turn_event() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(9);

    run_command(&mut app, &transport, "/compact keep the decisions").expect("compact queues");
    assert!(
        req_rx.try_recv().is_err(),
        "no ACP work before the boundary"
    );

    let responder = burin_tui_engine::LocalHostResponder;
    let terminal = json!({
        "jsonrpc": "2.0",
        "id": 9,
        "result": { "stopReason": "end_turn" }
    })
    .to_string();
    handle_frame(
        &mut app,
        &transport,
        &responder,
        false,
        &terminal,
        &mut |_| Ok(()),
    )
    .expect("terminal frame");

    let compact = req_rx.try_recv().expect("deferred compact request");
    assert_eq!(compact["method"], json!("session/set_config_option"));
    assert_eq!(compact["params"]["configId"], json!("compact"));
    assert_eq!(
        compact["params"]["instructions"],
        json!("keep the decisions")
    );
    assert!(req_rx.try_recv().is_err(), "deferred command runs once");
}

/// `/clear` drops any follow-up suggestion chips and usage totals left over
/// from a prior completed turn. They reference the transcript that was just
/// wiped, so stale reset-state UI would be incoherent.
#[test]
fn clear_drops_stale_follow_up_chips_and_usage() {
    use crate::core::{FollowUpKind, FollowUpSuggestion};
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.runtime
        .sync_usage_totals_from_turn(8_000, 400, 100, 50, 0.05);
    app.set_follow_up_suggestions(vec![FollowUpSuggestion {
        kind: FollowUpKind::Todo,
        label: "Finish the TODO".into(),
        prompt: "address the TODO".into(),
        evidence: "TODO: wire it up".into(),
    }]);
    assert!(app.has_follow_up_suggestions());
    assert_eq!(app.runtime.total_tokens(), 8_400);
    assert!(app.runtime.total_cost_usd() > 0.0);

    run_command(&mut app, &transport, "/clear").expect("clear ok");
    assert!(!app.has_follow_up_suggestions(), "follow-up chips cleared");
    assert_eq!(app.runtime.total_tokens(), 0, "usage totals cleared");
    assert_eq!(app.runtime.total_cost_usd(), 0.0, "cost total cleared");
}

/// A late `Response` frame for the prompt cancelled by `/clear` no longer
/// matches the (now-cleared) `active_prompt_id`, so it is harmlessly ignored —
/// it does not resurrect or re-finalize the cleared conversation.
#[test]
fn late_response_after_clear_is_ignored() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(9);
    app.timeline.append_message(MessageRole::User, "do work");
    app.runtime.set_status(AgentStatus::Running);

    run_command(&mut app, &transport, "/clear").expect("clear ok");
    assert_eq!(app.active_prompt_id, None);

    // The engine's late reply for prompt 9 arrives after the clear.
    let terminal = apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(9),
            result: json!({}),
        },
    );
    assert!(
        !terminal,
        "stale response for a cleared prompt is non-terminal"
    );
    assert_eq!(app.timeline.messages().count(), 0, "no resurrection");
}

/// `/clear` with a tool blocked on approval answers the approval as cancelled
/// on the wire (so harn's waiter unblocks) before wiping — never dropped.
#[test]
fn clear_answers_pending_approval() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(4);
    park_wire_approval(&mut app, 7);

    run_command(&mut app, &transport, "/clear").expect("clear ok");

    // First frame: the cancelled permission reply on the approval's wire id.
    let reply = req_rx.try_recv().expect("approval answered on the wire");
    assert_eq!(reply["id"], json!(7));
    assert_eq!(reply["result"]["outcome"]["outcome"], json!("cancelled"));
    // Then the turn cancel.
    let cancel = req_rx.try_recv().expect("turn cancelled");
    assert_eq!(cancel["method"], json!("session/cancel"));

    assert!(app.approval.is_none(), "approval cleared");
    assert_eq!(app.active_prompt_id, None);
}

/// `/cancel` with a tool blocked on approval (and an active turn) answers the
/// approval, notifies harn, and finalizes locally — the unified teardown.
#[test]
fn cancel_answers_pending_approval_and_marks_tools() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(4);
    app.timeline.begin_tool_call("run-1", "run");
    park_wire_approval(&mut app, 11);

    let notice = run_command(&mut app, &transport, "/cancel")
        .expect("cancel ok")
        .expect("notice");
    assert_eq!(notice, "Cancelled the running turn.");

    let reply = req_rx.try_recv().expect("approval answered");
    assert_eq!(reply["id"], json!(11));
    assert_eq!(reply["result"]["outcome"]["outcome"], json!("cancelled"));
    let cancel = req_rx.try_recv().expect("turn cancelled");
    assert_eq!(cancel["method"], json!("session/cancel"));

    assert!(app.approval.is_none());
    assert_eq!(app.active_prompt_id, None);
    // The in-flight tool call is left terminal (cancelled), not spinning.
    let tool = app.timeline.tool_calls().next().expect("the tool call");
    assert!(tool.status.is_terminal(), "in-flight tool marked terminal");
}

/// `/cancel` with no active turn but a parked spend stop card still resolves it
/// (the stop card has no wire waitpoint, so nothing is sent, but the modal
/// clears rather than reporting "Nothing to cancel").
#[test]
fn cancel_resolves_stop_card_without_active_turn() {
    use burin_tui_render::{spend::stop_card_request, STOP_CARD_REQUEST_ID};
    use burin_tui_session_core::BudgetCeilingFacts;
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    let card = stop_card_request(
        BudgetCeilingFacts {
            kind: Some("call_budget".to_string()),
            spent_usd: Some(1.0),
            ..Default::default()
        },
        app.runtime.spend_limits(),
    );
    assert_eq!(card.request_id, STOP_CARD_REQUEST_ID);
    park_approval(&mut app, card, Value::Null);

    let notice = run_command(&mut app, &transport, "/cancel")
        .expect("cancel ok")
        .expect("notice");
    assert_eq!(notice, "Dismissed the pending approval.");
    assert!(app.approval.is_none(), "stop card cleared");
    // No wire frame for a client-originated stop card.
    assert!(req_rx.try_recv().is_err(), "stop card sends nothing");
}

/// `/cancel` with nothing in flight is an idempotent no-op with a clear message.
#[test]
fn cancel_with_nothing_in_flight_is_noop() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());

    let notice = run_command(&mut app, &transport, "/cancel")
        .expect("cancel ok")
        .expect("notice");
    assert_eq!(notice, "Nothing to cancel.");
    assert!(req_rx.try_recv().is_err(), "no frames for a no-op cancel");
}

/// `/quit` mid-turn notifies harn to cancel and answers any pending approval
/// before tearing down — the in-process engine is never abandoned with a live
/// turn or a blocked waiter.
#[test]
fn quit_mid_turn_stands_down_engine() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(3);
    park_wire_approval(&mut app, 5);

    run_command(&mut app, &transport, "/quit").expect("quit ok");
    assert!(app.should_quit, "quit requested");

    let reply = req_rx.try_recv().expect("approval answered on quit");
    assert_eq!(reply["id"], json!(5));
    let cancel = req_rx.try_recv().expect("turn cancelled on quit");
    assert_eq!(cancel["method"], json!("session/cancel"));
    assert_eq!(app.active_prompt_id, None);
    // The turn's cancel already stopped the session's background commands.
    assert!(req_rx.try_recv().is_err(), "one cancel per quit");
}

/// `/quit` with no turn running still stops the session's background
/// commands: a command an earlier turn started outlives that turn, and only
/// Harn's `session/cancel` notification reaches it.
#[test]
fn quit_when_idle_stops_background_commands() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());

    run_command(&mut app, &transport, "/quit").expect("quit ok");
    assert!(app.should_quit);

    let cancel = req_rx
        .try_recv()
        .expect("background commands stopped on quit");
    assert_eq!(cancel["method"], json!("session/cancel"));
    assert_eq!(cancel["params"]["sessionId"], json!("sess-1"));
    assert!(
        cancel.get("id").is_none(),
        "cancel is a notification, no id"
    );
    assert!(req_rx.try_recv().is_err(), "one cancel per quit");
}

/// Without a session there is nothing to stop, so quit stays off the wire.
#[test]
fn quit_without_a_session_sends_nothing() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();

    app.request_quit(&transport);
    assert!(app.should_quit);
    assert!(req_rx.try_recv().is_err());
}

/// Ctrl+C draws the quit notice before the loop hands over to the exit work,
/// so the keypress visibly lands even when that work is slow.
#[tokio::test(flavor = "current_thread")]
async fn quit_draws_the_quitting_notice_before_the_loop_exits() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let (key_tx, key_rx) = tokio::sync::mpsc::unbounded_channel();
    let (_frame_tx, mut frame_rx) = tokio::sync::mpsc::unbounded_channel::<String>();
    let keymap = burin_tui_input::KeyMap::defaults();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    key_tx
        .send(AppInput::Key(ctrl(KeyCode::Char('c'))))
        .expect("queue Ctrl+C");

    let mut drawn = Vec::new();
    tokio::time::timeout(
        std::time::Duration::from_secs(5),
        run_core(
            &mut app,
            &transport,
            key_rx,
            &mut frame_rx,
            &keymap,
            &NullResponder,
            |app| {
                drawn.push(app.notice_text().map(ToString::to_string));
                Ok(())
            },
        ),
    )
    .await
    .expect("quit ends the loop")
    .expect("run core");

    assert!(app.should_quit);
    assert_eq!(
        drawn.last().cloned().flatten().as_deref(),
        Some(QUITTING_NOTICE),
        "the last frame before exit shows the quit notice"
    );
    assert!(QUITTING_NOTICE.starts_with("Quitting…"));
}

/// Ctrl+C on a fresh session whose store is locked by another process.
/// Discarding the unused launch seed is a store write that waits out the
/// store's busy timeout, so the accepted quit must leave it to the exit path
/// instead of doing it before "Quitting…" can draw.
#[test]
fn quit_leaves_store_cleanup_to_the_exit_path() {
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let project = dir.path().to_string_lossy().into_owned();
    burin_tui_util::conversation_store::persist_interactive_session_open(
        &project,
        &burin_tui_util::conversation_store::InteractiveConversationSeed {
            session_id: "locked-launch",
            parent_session_id: None,
            title: Some("New conversation"),
            provider: "ollama",
            model: "qwen3-coder",
            source: "tui",
        },
    )
    .expect("seed unused launch");
    let database = burin_tui_util::session_catalog::canonical_session_store_path(&project);
    let lock = rusqlite::Connection::open(&database).expect("open store");
    lock.execute_batch("BEGIN EXCLUSIVE")
        .expect("hold the store's write lock");

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(project.clone());
    app.session_id = Some("locked-launch".into());
    app.request_quit(&transport);

    // The decision the quit made: notice drawn, store work deferred.
    assert_eq!(app.notice_text(), Some(QUITTING_NOTICE));
    let cleanup = app
        .quit_store_cleanup
        .take()
        .expect("store cleanup left for the exit path");
    let seeds: i64 = lock
        .query_row(
            "SELECT COUNT(*) FROM sessions WHERE id = 'locked-launch'",
            [],
            |row| row.get(0),
        )
        .expect("read the seed under the held lock");
    assert_eq!(seeds, 1, "the quit keypress did not touch the store");

    // Once the store is free, the deferred cleanup still does its job.
    lock.execute_batch("ROLLBACK").expect("release the lock");
    drop(lock);
    cleanup.run().expect("discard unused launch");
    assert!(
        burin_tui_util::session_catalog::describe_project_session(&project, "locked-launch")
            .expect("describe")
            .is_none(),
        "the unused launch is discarded by the exit path"
    );
}

/// Exit work stuck on a slow store ends at the exit budget, and a second
/// Ctrl+C ends it before the budget does. Both verdicts are the decision the
/// exit path made while the stuck work was still unfinished.
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn stuck_exit_work_ends_on_its_budget_or_a_second_ctrl_c() {
    use burin_tui_util::test_gate::BlockedWork;

    // A plain thread rather than the blocking pool: paused time does not
    // auto-advance while a `spawn_blocking` task runs.
    async fn stuck_on(work: std::sync::Arc<BlockedWork>) {
        let (done_tx, done_rx) = tokio::sync::oneshot::channel();
        std::thread::spawn(move || {
            work.enter_and_block();
            let _ = done_tx.send(());
        });
        let _ = done_rx.await;
    }

    let over_budget = BlockedWork::new();
    let (_key_tx, mut key_rx) = tokio::sync::mpsc::unbounded_channel();
    let exit = run_quit_exit(&mut key_rx, QUIT_EXIT_BUDGET, stuck_on(over_budget.clone())).await;
    assert!(matches!(exit, QuitExit::OverBudget), "{exit:?}");
    over_budget.assert_unfinished("the exit must end on its budget");
    over_budget.release();

    let forced = BlockedWork::new();
    let (key_tx, mut key_rx) = tokio::sync::mpsc::unbounded_channel();
    key_tx
        .send(AppInput::Key(ctrl(KeyCode::Char('c'))))
        .expect("queue Ctrl+C");
    let exit = run_quit_exit(&mut key_rx, QUIT_EXIT_BUDGET, stuck_on(forced.clone())).await;
    assert!(matches!(exit, QuitExit::Forced), "{exit:?}");
    forced.assert_unfinished("a second Ctrl+C must not wait for the exit work");
    forced.release();
}

/// A second Ctrl+C while the exit work runs ends the wait at once; other keys
/// do not.
#[tokio::test(flavor = "current_thread")]
async fn second_ctrl_c_forces_a_slow_quit() {
    let (key_tx, mut key_rx) = tokio::sync::mpsc::unbounded_channel();
    key_tx
        .send(AppInput::Key(KeyEvent::new(
            KeyCode::Char('c'),
            KeyModifiers::NONE,
        )))
        .expect("queue plain c");
    key_tx
        .send(AppInput::Key(ctrl(KeyCode::Char('c'))))
        .expect("queue Ctrl+C");

    let forced = tokio::time::timeout(
        std::time::Duration::from_secs(5),
        run_until_force_quit(&mut key_rx, std::future::pending::<()>()),
    )
    .await
    .expect("second Ctrl+C ends a stuck exit");
    assert_eq!(forced, None);

    // Exit work that finishes first is returned, and a closed key channel
    // does not end the wait early.
    drop(key_tx);
    let finished = run_until_force_quit(&mut key_rx, async {
        tokio::task::yield_now().await;
        7
    })
    .await;
    assert_eq!(finished, Some(7));
}

/// A broken transport cannot prevent quit from finalizing local turn state.
/// The approval reply and cancel notification may be undeliverable, but the UI
/// must not leave a streaming message or running tool behind as it exits.
#[test]
fn quit_finalizes_locally_when_transport_is_down() {
    let (transport, req_rx) = ChannelTransport::for_test();
    drop(req_rx);
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(3);
    app.timeline.begin_streaming();
    app.timeline.begin_tool_call("tool-1", "run");
    park_wire_approval(&mut app, 5);

    app.request_quit(&transport);

    assert!(app.should_quit);
    assert!(app.approval.is_none());
    assert_eq!(app.active_prompt_id, None);
    assert!(!app.timeline.is_streaming());
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
    assert!(
        app.timeline
            .tool_call("tool-1")
            .expect("tool call retained")
            .status
            .is_terminal(),
        "running tool becomes terminal"
    );
}

/// Esc-dismiss of an approval still answers it as cancelled (the shared helper
/// preserves the original `dismiss_modal` contract after the DRY refactor).
#[test]
fn dismiss_modal_still_answers_wire() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(2);
    park_wire_approval(&mut app, 8);

    dismiss_modal(&mut app, &transport).expect("dismiss");
    let reply = req_rx.try_recv().expect("dismiss answers the wire");
    assert_eq!(reply["id"], json!(8));
    assert_eq!(reply["result"]["outcome"]["outcome"], json!("cancelled"));
    assert!(app.approval.is_none());
    // Turn still active → runtime resumes Running so the loop keeps painting.
    assert_eq!(app.runtime.status(), AgentStatus::Running);
}

/// `cancel_turn` (the Esc-while-streaming path) answers a pending approval too,
/// so the two entry points share one "never drop an owed reply" rule.
#[test]
fn cancel_turn_answers_pending_approval() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(1);
    park_wire_approval(&mut app, 6);

    cancel_turn(&mut app, &transport).expect("cancel turn");
    let reply = req_rx.try_recv().expect("approval answered");
    assert_eq!(reply["id"], json!(6));
    let cancel = req_rx.try_recv().expect("turn cancelled");
    assert_eq!(cancel["method"], json!("session/cancel"));
    assert!(app.approval.is_none());
    assert_eq!(app.active_prompt_id, None);
}
