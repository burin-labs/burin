use super::*;
use burin_tui_protocol::{HostResponder, HostResponse};
use serde_json::json;

#[test]
fn captured_whole_reply_does_not_repeat_its_streamed_messages() {
    use super::test_frames::{
        call_progress_frame, iteration_end_event_frame, prompt_response_frame,
    };

    let root = tempfile::tempdir().unwrap();
    let responder = BurinHostResponder::new(root.path());
    let mut drained = DrainedPromptTurn::default();
    let mut pump = |_: Value, method: &str, params: &Value| {
        assert!(matches!(
            responder.respond(method, params),
            HostResponse::Ok(Value::Bool(true))
        ));
        Ok(responder.peek_result())
    };
    for frame in [
        call_progress_frame(
            "segmented-reply",
            json!({"call_id":"first", "visible_text":"Added subtract. "}),
        ),
        iteration_end_event_frame("segmented-reply", 1, 0.0, 1, 1, 0, 0),
        call_progress_frame(
            "segmented-reply",
            json!({"call_id":"second", "visible_text":"Verified it."}),
        ),
        json!({"jsonrpc":"2.0", "id":90, "method":"host/call", "params":{
            "name":"runtime.set_result", "args":{"text":"Added subtract. Verified it."}
        }})
        .to_string(),
        prompt_response_frame(41),
    ] {
        drained.handle_frame(&frame, 41, None, &mut pump).unwrap();
    }
    assert!(drained.completed);
    assert_eq!(drained.acc.assistant_text, "Added subtract. Verified it.");
    let turn = finish_agent_turn(
        drained,
        AgentTurnContext {
            local_preview: false,
            runtime_result: responder.take_result(),
            resolved_flags: None,
            feature_audit: None,
            peer_coordination: None,
            abandonment: None,
            completion_receipt: None,
            context_assembly: None,
            pipeline_root: None,
            control_requests: Vec::new(),
            control_events: None,
            permission_verdicts: Vec::new(),
            session_id: "segmented-reply".into(),
            session_projection: None,
            session_mode_id: None,
            wall_clock_ms: 0,
            prompt_started_at: None,
        },
    );
    assert_eq!(turn.assistant_text, "Added subtract. Verified it.");
    assert_eq!(
        turn.assistant_messages,
        ["Added subtract. ", "Verified it."]
    );
    assert_eq!(
        turn.host_requests[0].operation,
        "host/call:runtime.set_result"
    );
}

#[test]
fn captured_host_reply_preserves_terminal_order_without_streamed_text() {
    const PROMPT_ID: u64 = 41;
    for kind in [
        "provider_error",
        "runtime_error",
        "policy_budget",
        "user_cancelled",
    ] {
        for reply_first in [false, true] {
            for response_only in [false, true] {
                if response_only && !reply_first {
                    // Response metadata arrives after the captured reply.
                    continue;
                }
                let root = tempfile::tempdir().unwrap();
                let responder = BurinHostResponder::new(root.path());
                let terminal = json!({"kind": kind, "reason": "test", "owner": "test"});
                let checkpoint = json!({
                    "jsonrpc": "2.0", "method": "_harn/agentEvent", "params": {
                        "sessionId": "sess", "kind": "typed_checkpoint",
                        "checkpoint": {"schema": "harn.agent_terminal.v1", "terminal": terminal}
                    }
                });
                let reply = json!({
                    "jsonrpc": "2.0", "id": 90, "method": "host/call",
                    "params": {"name": "runtime.set_result", "args": {"text": "Captured reply"}}
                });
                let mut result = json!({"stopReason": "end_turn"});
                if response_only {
                    result["_meta"] = json!({"harn": {"terminal": terminal}});
                }
                let mut frames = Vec::new();
                if !reply_first {
                    frames.push(checkpoint.clone());
                }
                frames.push(reply);
                if reply_first && !response_only {
                    frames.push(checkpoint);
                }
                frames.push(json!({"jsonrpc": "2.0", "id": PROMPT_ID, "result": result}));

                let mut drained = DrainedPromptTurn::default();
                let mut pump = |_: Value, method: &str, params: &Value| {
                    assert!(matches!(
                        responder.respond(method, params),
                        HostResponse::Ok(Value::Bool(true))
                    ));
                    Ok(responder.peek_result())
                };
                for frame in frames {
                    if frame["id"] == PROMPT_ID && !response_only {
                        drained.record_budget_exhausted(
                            serde_json::from_value(json!({"kind": "max_iterations"})).unwrap(),
                        );
                        drained.seal_budget_without_response();
                        assert_eq!(
                            drained.completed,
                            reply_first && kind != "user_cancelled",
                            "budget fallback must use the captured reply and terminal order"
                        );
                    }
                    drained
                        .handle_frame(&frame.to_string(), PROMPT_ID, None, &mut pump)
                        .unwrap();
                }
                let completed = reply_first && kind != "user_cancelled";
                assert_eq!(
                    drained.completed, completed,
                    "{kind}, reply_first={reply_first}, response_only={response_only}"
                );
                assert_eq!(drained.terminal_outcome, Some(terminal));
                assert_eq!(drained.late_terminal.is_some(), completed);
                assert_eq!(drained.incomplete_reason.is_some(), !completed);
                assert!(
                    drained.assistant_text.is_empty(),
                    "this case must not obtain a streamed text witness"
                );
                assert!(drained.acc.has_final_response());
                assert_eq!(
                    drained.host_requests[0].operation,
                    "host/call:runtime.set_result"
                );
                assert_eq!(
                    responder.take_result(),
                    Some(json!("Captured reply")),
                    "frame reduction must not consume the final presentation reply"
                );
            }
        }
    }
}
