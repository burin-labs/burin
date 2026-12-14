//! Cancelling a turn: what the wire carries, what the transcript keeps, and
//! what a late frame must not resurrect.
//!
//! Split out of `approvals.rs` when that file crossed the crate's 1500-line
//! cap. No test changed in the move.

use super::super::events::cancel_turn;
use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_engine::RenderEvent;
use burin_tui_state::AgentStatus;
use serde_json::{json, Value};

#[test]
fn response_only_terminals_preserve_reply_order_and_authoritative_stops() {
    for has_reply in [false, true] {
        for checkpoint_first in [false, true] {
            for kind in [
                "user_cancelled",
                "policy_stop",
                "policy_no_progress",
                "policy_budget",
                "completion_unverified",
                "policy_thrash",
                "policy_guardrail",
                "provider_error",
                "runtime_error",
                "suspended",
                "unknown",
                "future_kind",
                "natural",
            ] {
                let project = crate::core::tests::canonical_tempdir().unwrap();
                let mut app = App::new_with_project_root(project.path().to_string_lossy());
                app.active_prompt_id = Some(7);
                app.runtime.set_status(AgentStatus::Running);
                app.timeline.begin_tool_call("unfinished", "run");
                if has_reply {
                    apply_render_event(
                        &mut app,
                        &RenderEvent::AgentMessageChunk {
                            session_id: "response-terminal".into(),
                            text: "Delivered reply".into(),
                        },
                    );
                }
                let terminal = json!({"kind":kind, "owner":"harness", "reason":"fixture-terminal"});
                let completes = kind == "natural"
                    || (has_reply
                        && matches!(kind, "provider_error" | "runtime_error" | "policy_budget"));
                if checkpoint_first {
                    apply_render_event(
                        &mut app,
                        &super::agent_event(
                            "typed_checkpoint",
                            json!({
                                "checkpoint": {"schema": "harn.agent_terminal.v1", "terminal": terminal}
                            }),
                        ),
                    );
                    assert_eq!(
                        app.turn_ended_on_terminal_stop, !completes,
                        "checkpoint {kind} with reply={has_reply} must preserve terminal ordering"
                    );
                }
                assert!(apply_render_event(
                    &mut app,
                    &RenderEvent::Response {
                        id: json!(7),
                        result: json!({"_meta":{"harn":{"terminal":terminal}}}),
                    }
                ));
                assert_eq!(app.active_prompt_id, None);
                assert_eq!(app.runtime.status(), AgentStatus::Idle);
                assert_eq!(app.turn_acc.terminal_outcome, Some(terminal));
                assert!(app
                    .timeline
                    .tool_call("unfinished")
                    .unwrap()
                    .status
                    .is_terminal());
                let message = app.timeline.messages().last();
                if completes && has_reply {
                    assert!(
                        message.is_some_and(|message| message.turn_duration_ms.is_some()),
                        "{kind} with reply={has_reply} must reach completion presentation"
                    );
                } else if !completes {
                    assert_eq!(
                        message.and_then(|message| message.turn_duration_ms),
                        None,
                        "{kind} must not earn a completed-turn badge"
                    );
                    assert!(
                        app.notice_text().is_some_and(|text| !text.is_empty()),
                        "{kind} must explain its stop"
                    );
                }
            }
        }
    }
}

#[test]
fn captured_runtime_replies_preserve_terminal_order_without_streamed_text() {
    for kind in [
        "provider_error",
        "runtime_error",
        "policy_budget",
        "user_cancelled",
    ] {
        for reply_first in [false, true] {
            let project = crate::core::tests::canonical_tempdir().unwrap();
            let mut app = App::new_with_project_root(project.path().to_string_lossy());
            app.active_prompt_id = Some(7);
            app.runtime.set_status(AgentStatus::Running);
            let terminal = json!({"kind":kind, "owner":"harness", "reason":"fixture-terminal"});
            if reply_first {
                app.turn_final_reply = Some(json!("Captured final reply"));
            }
            apply_render_event(
                &mut app,
                &super::agent_event(
                    "typed_checkpoint",
                    json!({"checkpoint":{"schema":"harn.agent_terminal.v1","terminal":terminal}}),
                ),
            );
            let completes = reply_first && kind != "user_cancelled";
            assert_eq!(app.turn_ended_on_terminal_stop, !completes);
            if !reply_first {
                app.turn_final_reply = Some(json!("Captured final reply"));
            }
            assert!(apply_render_event(
                &mut app,
                &RenderEvent::Response {
                    id: json!(7),
                    result: json!({"_meta":{"harn":{"terminal":terminal}}}),
                },
            ));
            assert_eq!(app.runtime.status(), AgentStatus::Idle);
            assert_eq!(
                app.timeline
                    .messages()
                    .last()
                    .and_then(|message| message.turn_duration_ms)
                    .is_some(),
                completes,
                "{kind}, captured reply first={reply_first} must preserve observed ordering",
            );
        }
    }
}

#[test]
fn response_metadata_follows_an_already_captured_runtime_reply() {
    for kind in [
        "provider_error",
        "runtime_error",
        "policy_budget",
        "user_cancelled",
    ] {
        let project = crate::core::tests::canonical_tempdir().unwrap();
        let mut app = App::new_with_project_root(project.path().to_string_lossy());
        app.active_prompt_id = Some(7);
        app.runtime.set_status(AgentStatus::Running);
        app.turn_final_reply = Some(json!("Captured final reply"));
        assert!(apply_render_event(
            &mut app,
            &RenderEvent::Response {
                id: json!(7),
                result: json!({"_meta":{"harn":{"terminal":{
                    "kind":kind,"owner":"harness","reason":"fixture-terminal"
                }}}}),
            },
        ));
        assert_eq!(
            app.timeline
                .messages()
                .last()
                .and_then(|message| message.turn_duration_ms)
                .is_some(),
            kind != "user_cancelled",
            "{kind} must classify the captured response before presentation",
        );
    }
}

#[test]
fn every_stop_control_preserves_late_receipts_outside_the_new_turn() {
    for control in ["escape", "/cancel", "quit"] {
        for acknowledged in [true, false] {
            let project = crate::core::tests::canonical_tempdir().unwrap();
            let mut app = App::new_with_project_root(project.path().to_string_lossy());
            let (transport, mut rx) = ChannelTransport::for_test();
            app.session_id = Some("stop-control-receipt".into());
            app.submit_text(&transport, "old turn").unwrap();
            let old_id = app.active_prompt_id.unwrap();
            assert_eq!(rx.try_recv().unwrap()["method"], "session/prompt");
            match control {
                "escape" => cancel_turn(&mut app, &transport).unwrap(),
                "quit" => app.request_quit(&transport),
                command => {
                    run_command(&mut app, &transport, command).unwrap();
                }
            }
            assert_eq!(rx.try_recv().unwrap()["method"], "session/cancel");
            assert_eq!(app.active_prompt_id, None);
            let pending = app.cancelled_prompt_receipts.diagnostic_lines().join("\n");
            assert!(pending.contains(&format!("1 pending [{old_id}], 0 unmeasured []")));
            // A quit client can receive the old response before disconnect.
            // Simulate a new prompt to falsify accidental live-turn adoption.
            app.should_quit = false;
            app.submit_text(&transport, "new turn").unwrap();
            let new_id = app.active_prompt_id.unwrap();
            assert_ne!(old_id, new_id);
            assert_eq!(rx.try_recv().unwrap()["method"], "session/prompt");
            let terminal =
                json!({"kind":"user_cancelled", "owner":"user", "reason":"session/cancel"});
            let event = if acknowledged {
                RenderEvent::Response {
                    id: json!(old_id),
                    result: json!({"_meta":{"harn":{"terminal":terminal}}}),
                }
            } else {
                RenderEvent::Error {
                    id: json!(old_id),
                    code: -32603,
                    message: "cancelled transport".into(),
                    data: None,
                }
            };
            assert!(!apply_render_event(&mut app, &event));
            assert_eq!(app.active_prompt_id, Some(new_id));
            assert_eq!(app.runtime.status(), AgentStatus::Running);
            assert_eq!(app.turn_acc.terminal_outcome, None);
            if acknowledged {
                assert_eq!(
                    app.cancelled_prompt_receipts.last_terminal(),
                    Some((old_id, Some(&terminal)))
                );
            } else {
                assert_eq!(app.cancelled_prompt_receipts.unacknowledged(), &[old_id]);
                assert_eq!(app.cancelled_prompt_receipts.last_terminal(), None);
            }
        }
    }
}

#[test]
fn clear_preserves_stopped_receipts_across_the_new_session_handshake() {
    use super::super::runtime::{handle_background_update, handle_frame};

    for acknowledged in [true, false] {
        for receipt_before_handshake in [true, false] {
            let project = crate::core::tests::canonical_tempdir().unwrap();
            let mut app = App::new_with_project_root(project.path().to_string_lossy());
            let (transport, mut rx) = ChannelTransport::for_test();
            let responder = burin_tui_engine::LocalHostResponder;
            app.session_id = Some("old-session".into());
            app.host_session_controls.set_selected_model_policy(
                "anthropic",
                "claude-haiku-5-5",
                None,
                None,
                Some("high"),
            );
            app.submit_text(&transport, "old turn").unwrap();
            let old_id = app.active_prompt_id.unwrap();
            assert_eq!(rx.try_recv().unwrap()["method"], "session/prompt");

            run_command(&mut app, &transport, "/clear").unwrap();
            assert_eq!(rx.try_recv().unwrap()["method"], "session/cancel");
            let fresh = rx.try_recv().expect("clear opens a new session");
            assert_eq!(fresh["method"], "session/new");
            app.submit_text(&transport, "new turn").unwrap();
            handle_background_update(
                &mut app,
                &transport,
                crate::core::BackgroundUpdate::SessionGoalCleared {
                    session_id: "old-session".into(),
                    result: Ok(()),
                },
            )
            .unwrap();
            assert_eq!(app.queued_prompts.len(), 1);
            assert_eq!(app.active_prompt_id, None);
            assert!(rx.try_recv().is_err(), "new work must wait for the session");

            let terminal =
                json!({"kind":"user_cancelled", "owner":"user", "reason":"session/cancel"});
            let old_reply = if acknowledged {
                json!({"jsonrpc":"2.0", "id":old_id, "result":{"_meta":{"harn":{"terminal":terminal}}}})
            } else {
                json!({"jsonrpc":"2.0", "id":old_id, "error":{"code":-32603,"message":"cancelled transport"}})
            };
            let deliver = |app: &mut App, frame: &Value| {
                handle_frame(
                    app,
                    &transport,
                    &responder,
                    false,
                    &frame.to_string(),
                    &mut |_| Ok(()),
                )
                .unwrap();
            };
            if receipt_before_handshake {
                deliver(&mut app, &old_reply);
                assert_eq!(app.active_prompt_id, None);
                assert_eq!(app.queued_prompts.len(), 1);
                assert!(rx.try_recv().is_err(), "the new session is not ready yet");
            }

            deliver(
                &mut app,
                &json!({"jsonrpc":"2.0", "id":fresh["id"], "result":{"sessionId":"new-session"}}),
            );
            for (method, config) in [
                ("session/set_config_option", Some("model")),
                ("session/set_config_option", Some("thought_level")),
                ("session/set_mode", None),
            ] {
                let request = rx.try_recv().expect("new session configuration request");
                assert_eq!(request["method"], method);
                assert_eq!(request["params"]["sessionId"], "new-session");
                if let Some(config) = config {
                    assert_eq!(request["params"]["configId"], config);
                }
                deliver(
                    &mut app,
                    &json!({"jsonrpc":"2.0", "id":request["id"], "result":{}}),
                );
            }
            if !receipt_before_handshake {
                assert_eq!(app.session_id.as_deref(), Some("old-session"));
                assert_eq!(app.active_prompt_id, None);
                assert_eq!(app.queued_prompts.len(), 1);
                assert!(app.cancelled_prompt_receipts.has_pending());
                assert!(rx.try_recv().is_err(), "the stopped turn has not settled");
                deliver(&mut app, &old_reply);
            }

            let prompt = rx
                .try_recv()
                .expect("queued work reaches the fresh session");
            assert_eq!(prompt["method"], "session/prompt");
            assert_eq!(prompt["params"]["sessionId"], "new-session");
            let new_id = app.active_prompt_id.expect("new prompt is active");
            assert_ne!(old_id, new_id);
            assert_eq!(prompt["id"], json!(new_id));
            assert_eq!(app.session_id.as_deref(), Some("new-session"));
            assert_eq!(app.runtime.status(), AgentStatus::Running);
            assert_eq!(app.turn_acc.terminal_outcome, None);
            if acknowledged {
                assert_eq!(
                    app.cancelled_prompt_receipts.last_terminal(),
                    Some((old_id, Some(&terminal)))
                );
            } else {
                assert_eq!(app.cancelled_prompt_receipts.unacknowledged(), &[old_id]);
                assert_eq!(app.cancelled_prompt_receipts.last_terminal(), None);
            }

            // A duplicate late outcome for the old request cannot settle or
            // contaminate the new turn after its receipt has been recorded.
            deliver(&mut app, &old_reply);
            assert_eq!(app.active_prompt_id, Some(new_id));
            assert_eq!(app.runtime.status(), AgentStatus::Running);
            assert_eq!(app.turn_acc.terminal_outcome, None);
            assert!(app.queued_prompts.is_empty());
            assert!(apply_render_event(
                &mut app,
                &RenderEvent::Response {
                    id: json!(new_id),
                    result: json!({"stopReason":"end_turn"}),
                },
            ));
        }
    }
}

#[test]
fn cancelled_prompt_metadata_updates_only_its_receipt_after_a_new_turn_starts() {
    let project = crate::core::tests::canonical_tempdir().unwrap();
    let mut app = App::new_with_project_root(project.path().to_string_lossy());
    let (transport, mut rx) = ChannelTransport::for_test();
    app.session_id = Some("cancelled-receipt".into());
    app.submit_text(&transport, "old turn").unwrap();
    let old_id = app.active_prompt_id.expect("old prompt was submitted");
    let old_request = rx.try_recv().unwrap();
    assert_eq!(old_request["method"], "session/prompt");
    assert_eq!(old_request["id"], old_id);
    cancel_turn(&mut app, &transport).unwrap();
    assert_eq!(rx.try_recv().unwrap()["method"], "session/cancel");
    app.submit_text(&transport, "new turn").unwrap();
    let new_id = app.active_prompt_id.expect("new prompt was submitted");
    let new_request = rx.try_recv().unwrap();
    assert_eq!(new_request["method"], "session/prompt");
    assert_eq!(new_request["id"], new_id);
    assert_ne!(old_id, new_id);
    apply_render_event(
        &mut app,
        &RenderEvent::AgentMessageChunk {
            session_id: "cancelled-receipt".into(),
            text: "new reply".into(),
        },
    );
    assert!(app.timeline.is_streaming());
    let terminal = json!({"kind": "user_cancelled", "owner": "user", "reason": "session/cancel"});
    assert!(!apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(old_id),
            result: json!({"stopReason": "cancelled", "_meta": {"harn": {"terminal": terminal}}})
        }
    ));
    assert_eq!(app.active_prompt_id, Some(new_id));
    assert_eq!(app.runtime.status(), AgentStatus::Running);
    assert_eq!(app.turn_acc.assistant_text, "new reply");
    assert!(app.timeline.is_streaming());
    assert_eq!(app.turn_acc.terminal_outcome, None);
    assert!(!app.ignore_late_turn_frames);
    assert_eq!(
        app.cancelled_prompt_receipts.last_terminal(),
        Some((old_id, Some(&terminal)))
    );
    let report = run_command(&mut app, &transport, "/doctor")
        .unwrap()
        .unwrap();
    assert!(report.contains("0 pending [], 0 unmeasured []"));
    assert!(report.contains(&format!("Last received Stop response for prompt {old_id}:")));
    assert!(report.contains("\"kind\":\"user_cancelled\""));
    assert!(
        apply_render_event(
            &mut app,
            &RenderEvent::Response {
                id: json!(new_id),
                result: json!({"stopReason": "end_turn"}),
            }
        ),
        "the current prompt response must still settle the new turn"
    );
    assert_eq!(app.active_prompt_id, None);
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
    assert!(!app.timeline.is_streaming());
}

#[test]
fn stop_response_without_terminal_remains_unmeasured_in_doctor() {
    for result in [
        json!({"stopReason": "cancelled"}),
        json!({"_meta": {"harn": {"terminal": {"kind": "user_cancelled"}}}}),
    ] {
        let project = crate::core::tests::canonical_tempdir().unwrap();
        let mut app = App::new_with_project_root(project.path().to_string_lossy());
        let (transport, _rx) = ChannelTransport::for_test();
        app.session_id = Some("cancelled-receipt".into());
        app.active_prompt_id = Some(7);
        app.runtime.set_status(AgentStatus::Running);
        cancel_turn(&mut app, &transport).unwrap();
        let pending = run_command(&mut app, &transport, "/doctor")
            .unwrap()
            .unwrap();
        assert!(pending.contains("1 pending [7], 0 unmeasured []"));
        assert!(!apply_render_event(
            &mut app,
            &RenderEvent::Response {
                id: json!(7),
                result
            }
        ));
        assert!(app.ignore_late_turn_frames);
        let received = run_command(&mut app, &transport, "/doctor")
            .unwrap()
            .unwrap();
        assert!(received.contains("0 pending [], 1 unmeasured [7]"));
        assert!(received.contains("prompt 7: terminal unmeasured"));
        assert!(!received.contains("\"kind\":\"user_cancelled\""));
    }
}

#[test]
fn idle_and_unrelated_prompt_responses_cannot_adopt_stop_metadata() {
    for (active, id) in [
        (None, json!("nonnumeric")),
        (None, Value::Null),
        (Some(7), json!(8)),
    ] {
        let project = crate::core::tests::canonical_tempdir().unwrap();
        let mut app = App::new_with_project_root(project.path().to_string_lossy());
        app.active_prompt_id = active;
        let terminal =
            json!({"kind": "user_cancelled", "owner": "user", "reason": "session/cancel"});
        assert!(!apply_render_event(
            &mut app,
            &RenderEvent::Response {
                id,
                result: json!({"stopReason": "cancelled", "_meta": {"harn": {"terminal": terminal}}})
            }
        ));
        assert_eq!(app.active_prompt_id, active);
        assert_eq!(app.turn_acc.terminal_outcome, None);
        assert_eq!(app.cancelled_prompt_receipts.last_terminal(), None);
        assert!(!apply_render_event(
            &mut app,
            &RenderEvent::Error {
                id: if active.is_none() {
                    Value::Null
                } else {
                    json!(8)
                },
                code: -32603,
                message: "unrelated error".into(),
                data: None,
            }
        ));
        assert_eq!(app.active_prompt_id, active);
    }
}

#[test]
fn late_cancelled_prompt_error_is_unmeasured_and_cannot_fail_a_new_turn() {
    let project = crate::core::tests::canonical_tempdir().unwrap();
    let mut app = App::new_with_project_root(project.path().to_string_lossy());
    let (transport, mut rx) = ChannelTransport::for_test();
    app.session_id = Some("cancelled-receipt".into());
    app.submit_text(&transport, "old turn").unwrap();
    let old_id = app.active_prompt_id.unwrap();
    assert_eq!(rx.try_recv().unwrap()["id"], old_id);
    cancel_turn(&mut app, &transport).unwrap();
    assert_eq!(rx.try_recv().unwrap()["method"], "session/cancel");
    app.submit_text(&transport, "new turn").unwrap();
    let new_id = app.active_prompt_id.unwrap();
    assert_eq!(rx.try_recv().unwrap()["id"], new_id);
    assert_ne!(old_id, new_id);
    apply_render_event(
        &mut app,
        &RenderEvent::AgentMessageChunk {
            session_id: "cancelled-receipt".into(),
            text: "new reply".into(),
        },
    );
    assert!(app.timeline.is_streaming());
    assert!(!apply_render_event(
        &mut app,
        &RenderEvent::Error {
            id: json!(old_id),
            code: -32603,
            message: "transport error".into(),
            data: None,
        }
    ));
    assert_eq!(app.active_prompt_id, Some(new_id));
    assert_eq!(app.runtime.status(), AgentStatus::Running);
    assert!(!app.ignore_late_turn_frames);
    assert_eq!(app.turn_acc.assistant_text, "new reply");
    assert_eq!(app.turn_acc.terminal_outcome, None);
    assert!(app.timeline.is_streaming());
    let report = run_command(&mut app, &transport, "/doctor")
        .unwrap()
        .unwrap();
    assert!(report.contains(&format!("0 pending [], 1 unmeasured [{old_id}]")));
    assert!(apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(new_id),
            result: json!({"stopReason": "end_turn"}),
        }
    ));
    assert_eq!(app.active_prompt_id, None);
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
}

#[test]
fn an_active_cancelled_response_is_a_stop_not_a_completed_empty_reply() {
    let project = crate::core::tests::canonical_tempdir().unwrap();
    let mut app = App::new_with_project_root(project.path().to_string_lossy());
    app.session_id = Some("active-stop".into());
    app.active_prompt_id = Some(7);
    app.runtime.set_status(AgentStatus::Running);
    apply_render_event(
        &mut app,
        &RenderEvent::AgentMessageChunk {
            session_id: "active-stop".into(),
            text: "partial reply".into(),
        },
    );
    assert!(app.timeline.is_streaming());
    let terminal = json!({"kind": "user_cancelled", "owner": "user", "reason": "session/cancel"});
    assert!(apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(7),
            result: json!({"stopReason": "cancelled", "_meta": {"harn": {"terminal": terminal}}})
        }
    ));
    assert_eq!(app.turn_acc.terminal_outcome, Some(terminal));
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
    assert_eq!(app.active_prompt_id, None);
    assert!(!app.timeline.is_streaming());
}

#[test]
fn disconnect_releases_pending_stop_receipts_without_inventing_acknowledgements() {
    let project = crate::core::tests::canonical_tempdir().unwrap();
    let mut app = App::new_with_project_root(project.path().to_string_lossy());
    let (transport, _rx) = ChannelTransport::for_test();
    app.session_id = Some("cancelled-receipt".into());
    for id in [7, 8] {
        app.active_prompt_id = Some(id);
        app.runtime.set_status(AgentStatus::Running);
        cancel_turn(&mut app, &transport).unwrap();
    }
    apply_render_event(
        &mut app,
        &RenderEvent::EngineExited {
            reason: Some("disconnected".into()),
        },
    );
    assert_eq!(app.cancelled_prompt_receipts.unacknowledged(), &[7, 8]);
    assert_eq!(app.cancelled_prompt_receipts.last_terminal(), None);
    assert!(!app.cancelled_prompt_receipts.accept_response(7, &json!({})));
}

#[test]
fn cancel_turn_sends_session_cancel_and_returns_to_idle() {
    // active -> cancel -> idle: the notification is enqueued for the active
    // session, the turn finalizes, and any half-rendered tool call is
    // marked terminal.
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".to_string());
    app.active_prompt_id = Some(7);
    app.runtime.set_status(AgentStatus::Running);
    app.timeline.begin_streaming();
    app.timeline.push_delta("partial answer");
    app.timeline.begin_tool_call("call-1", "read"); // Running, not terminal

    apply_action(&mut app, &transport, Action::CancelTurn).expect("cancel");

    // Returned to idle, no in-flight prompt.
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
    assert_eq!(app.active_prompt_id, None);
    assert!(!app.timeline.is_streaming(), "streaming bubble finalized");
    assert!(app.notice_text().unwrap().contains("cancelled"));
    // The in-flight tool call is no longer left mid-flight.
    let entry = app.timeline.tool_call("call-1").expect("entry");
    assert!(entry.status.is_terminal(), "tool call marked terminal");

    // A `session/cancel` notification (no id) for the active session was
    // enqueued on the request channel.
    let frame = req_rx.try_recv().expect("a cancel frame was sent");
    assert_eq!(frame["method"], json!("session/cancel"));
    assert_eq!(frame["params"]["sessionId"], json!("sess-1"));
    assert!(frame.get("id").is_none(), "cancel is a notification, no id");
}

#[test]
fn cancel_turn_stops_each_running_row_when_tool_ids_repeat_across_turns() {
    for current_id in ["call-1", "call-2"] {
        let (transport, _req_rx) = ChannelTransport::for_test();
        let mut app = App::new();
        app.session_id = Some("sess-1".to_string());
        app.active_prompt_id = Some(7);
        app.runtime.set_status(AgentStatus::Running);
        app.timeline.begin_tool_call("call-1", "run");
        let prior_row = app.timeline.tool_call("call-1").unwrap().row_key;
        app.timeline.begin_turn();
        app.timeline.begin_tool_call(current_id, "read");
        let current_row = app.timeline.tool_call(current_id).unwrap().row_key;

        apply_action(&mut app, &transport, Action::CancelTurn).expect("cancel");

        for row_key in [prior_row, current_row] {
            let row = app
                .timeline
                .tool_call_by_row_key(row_key)
                .expect("original row");
            assert_eq!(row.status, burin_tui_state::ToolStatus::Interrupted);
            assert_eq!(
                row.output_preview.as_deref(),
                Some("stopped while running; it may already have taken effect")
            );
        }
        assert_eq!(app.timeline.tool_calls().count(), 2);
        assert!(app.stopped_tool_calls.contains(current_id));
        if current_id != "call-1" {
            assert!(!app.stopped_tool_calls.contains("call-1"));
        }
        apply_render_event(
            &mut app,
            &RenderEvent::ToolCallUpdate {
                session_id: "sess-1".into(),
                tool_call_id: current_id.into(),
                tool_name: None,
                status: "completed".into(),
                raw_input: None,
                raw_output: None,
                error_category: None,
                mutation_status: None,
            },
        );
        assert_eq!(
            app.timeline.tool_call_by_row_key(prior_row).unwrap().status,
            burin_tui_state::ToolStatus::Interrupted
        );
        assert_eq!(
            app.timeline
                .tool_call_by_row_key(current_row)
                .unwrap()
                .status,
            burin_tui_state::ToolStatus::Ok
        );
    }
}

#[test]
fn cancel_turn_keeps_running_command_in_the_transcript() {
    use burin_tui_state::{transcript_projection, ToolStatus, TranscriptBlock, TranscriptDensity};

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".to_string());
    app.active_prompt_id = Some(7);
    app.runtime.set_status(AgentStatus::Running);
    app.timeline
        .append_message(burin_tui_state::MessageRole::User, "Run the shell command");
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCall {
            session_id: "sess-1".into(),
            tool_call_id: "call-1".into(),
            tool_name: "run".into(),
            raw_input: Some(json!({"command": "sleep 40"})),
        },
    );

    apply_action(&mut app, &transport, Action::CancelTurn).expect("cancel");

    for density in [TranscriptDensity::Standard, TranscriptDensity::Full] {
        let blocks = transcript_projection::project(app.timeline.iter(), density);
        let row = blocks
            .iter()
            .find_map(|block| match block {
                TranscriptBlock::ToolCall(row) if row.id == "call-1" => Some(row),
                _ => None,
            })
            .expect("stopped command remains visible");
        assert_eq!(row.status, ToolStatus::Interrupted);
        assert_eq!(row.input_preview.as_deref(), Some("sleep 40"));
        assert_eq!(
            row.output_preview.as_deref(),
            Some("stopped while running; it may already have taken effect")
        );

        let config = burin_tui_render::RenderConfig {
            density,
            ..Default::default()
        };
        let model = app.view();
        let mut terminal = ratatui::Terminal::new(ratatui::backend::TestBackend::new(160, 30))
            .expect("test terminal");
        terminal
            .draw(|frame| {
                let _ = crate::view::draw(frame, &model, &config);
            })
            .expect("draw stopped command");
        let buffer = terminal.backend().buffer();
        let screen: String = (0..buffer.area.height)
            .flat_map(|y| (0..buffer.area.width).map(move |x| buffer[(x, y)].symbol()))
            .collect();
        assert!(screen.contains("sleep 40"), "command missing from screen");
        assert!(
            screen.contains("stopped while running"),
            "stopped outcome missing from screen"
        );
    }
}

/// The stop acknowledgement must survive the quietest density.
///
/// bc#6514 reported a stopped run as indistinguishable from a finished one: the
/// scrollback carried no stop acknowledgement at all. The row was being
/// written, but uncoded, so it classified as `Informational` and the transcript
/// projection dropped it at `minimal` — the density the reporting session ran
/// at. Asserting on the timeline rather than the status bar is the point: the
/// status line is transient, so a passing status-bar assertion says nothing
/// about what the reader can still see.
#[test]
fn cancelled_turn_notice_is_kept_at_every_density() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".to_string());
    app.active_prompt_id = Some(7);
    app.runtime.set_status(AgentStatus::Running);

    apply_action(&mut app, &transport, Action::CancelTurn).expect("cancel");

    let cancelled: Vec<_> = app
        .timeline
        .iter()
        .filter_map(|item| match &item.kind {
            burin_tui_state::TimelineKind::Notice(notice) if notice.text.contains("cancelled") => {
                Some(notice.clone())
            }
            _ => None,
        })
        .collect();
    assert_eq!(cancelled.len(), 1, "exactly one stop row: {cancelled:?}");
    let notice = &cancelled[0];
    assert_eq!(
        notice.code.as_deref(),
        Some(burin_tui_state::BURIN_TURN_CANCELLED_CODE),
        "the stop row must carry its code, or density decides by prose"
    );
    for density in [
        burin_tui_state::TranscriptDensity::Minimal,
        burin_tui_state::TranscriptDensity::Standard,
        burin_tui_state::TranscriptDensity::Full,
    ] {
        assert!(
            burin_tui_state::notice_visible_at(notice, density),
            "the reader's own stop must still be visible at {density:?}"
        );
    }
}

#[test]
fn cancel_turn_is_a_noop_when_idle() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".to_string());
    assert!(!app.is_turn_active());
    apply_action(&mut app, &transport, Action::CancelTurn).expect("noop");
    assert!(req_rx.try_recv().is_err(), "no cancel sent when idle");
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
}

#[test]
fn late_response_after_cancel_is_ignored() {
    // After a local cancel the prompt id is cleared, so harn's eventual
    // `Response`/`stopReason: cancelled` for the cancelled prompt no longer
    // matches and is a harmless no-op (no spurious state churn).
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    let (transport, _req_rx) = ChannelTransport::for_test();
    cancel_turn(&mut app, &transport).expect("cancel turn");
    let changed = apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(7),
            result: json!({ "stopReason": "cancelled" }),
        },
    );
    assert!(!changed, "stale response for a cleared prompt id is inert");
}

#[test]
fn late_tool_update_after_cancel_does_not_resurrect_working_timer() {
    // Esc/`/clear` clear active_prompt_id and Idle the runtime. A late
    // ToolCallUpdate from the cancelled turn must not call mark_running and
    // restart the Working elapsed clock.
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    app.runtime.set_status(AgentStatus::Running);
    let (transport, _req_rx) = ChannelTransport::for_test();
    cancel_turn(&mut app, &transport).expect("cancel turn");
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
    assert!(app
        .runtime
        .running_header(std::time::Instant::now())
        .is_none());

    let changed = apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s".into(),
            tool_call_id: "call_1".into(),
            tool_name: Some("run".into()),
            status: "in_progress".into(),
            raw_input: None,
            raw_output: None,
            error_category: None,
            mutation_status: None,
        },
    );
    assert!(!changed);
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
    assert!(
        app.runtime
            .running_header(std::time::Instant::now())
            .is_none(),
        "Working timer must stay cleared after cancel"
    );
}
