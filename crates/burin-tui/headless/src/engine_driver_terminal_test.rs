use super::test_frames::{
    assistant_chunk_frame, budget_exhausted_frame, drain_after_inactivity_timeout_uncontrolled,
};
use super::*;
use serde_json::json;

#[test]
fn matched_prompt_metadata_keeps_the_user_stop_terminal() {
    let terminal = json!({"kind": "user_cancelled", "reason": "session/cancel", "owner": "user"});
    let frame = json!({"jsonrpc": "2.0", "id": 41, "result": {
        "stopReason": "cancelled", "_meta": {"harn": {"terminal": terminal}}
    }});
    let mut drained = DrainedPromptTurn::default();
    let mut pump = |_: Value, _: &str, _: &Value| -> Result<Option<Value>> { Ok(None) };
    assert!(matches!(
        drained
            .handle_frame(
                &assistant_chunk_frame("stopped", "partial reply"),
                41,
                None,
                &mut pump
            )
            .unwrap(),
        FrameStep::Continue
    ));
    assert_eq!(drained.assistant_text, "partial reply");
    assert!(matches!(
        drained
            .handle_frame(&frame.to_string(), 41, None, &mut pump)
            .unwrap(),
        FrameStep::Completed
    ));
    assert_eq!(drained.terminal_outcome, Some(terminal.clone()));
    assert!(!drained.completed);
    assert!(
        drained.late_terminal.is_none(),
        "a user stop is not an incidental late fault"
    );
    assert_eq!(
        drained.incomplete_reason.as_deref(),
        Some("agent_terminal_user_cancelled")
    );
    let turn = AgentTurn {
        assistant_text: drained.assistant_text.clone(),
        terminal_outcome: drained.terminal_outcome.clone(),
        completed: drained.completed,
        incomplete_reason: drained.incomplete_reason.clone(),
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    assert_eq!(value["terminal"], terminal);
    assert_eq!(value["completed"], false);
}

#[test]
fn unrelated_response_metadata_cannot_seal_the_active_prompt() {
    for id in [json!(42), json!("unrelated"), Value::Null] {
        let frame = json!({"jsonrpc": "2.0", "id": id, "result": {"stopReason": "cancelled",
            "_meta": {"harn": {"terminal": {"kind": "user_cancelled", "owner": "user", "reason": "session/cancel"}}}}});
        let mut drained = DrainedPromptTurn::default();
        let mut pump = |_: Value, _: &str, _: &Value| -> Result<Option<Value>> { Ok(None) };
        // Another request's answer goes to the delivery ledger, never the prompt.
        assert!(!matches!(
            drained
                .handle_frame(&frame.to_string(), 41, None, &mut pump)
                .unwrap(),
            FrameStep::Completed
        ));
        assert!(drained.terminal_outcome.is_none());
        assert!(drained.prompt_result.is_none());
    }
}

#[test]
fn typed_policy_terminal_overrides_coarse_acp_completion() {
    const PROMPT_ID: u64 = 41;
    let terminal = json!({
        "kind": "policy_stop",
        "reason": "post_turn_stop",
        "owner": "policy",
    });
    let frames = [
        json!({
            "jsonrpc": "2.0",
            "method": "_harn/agentEvent",
            "params": {
                "sessionId": "sess-terminal",
                "kind": "typed_checkpoint",
                "checkpoint": {
                    "schema": "harn.agent_terminal.v1",
                    "terminal": terminal,
                },
            },
        }),
        json!({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": "sess-terminal",
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": { "type": "text", "text": "Stopped by policy." },
                },
            },
        }),
        json!({
            "jsonrpc": "2.0",
            "id": PROMPT_ID,
            "result": { "stopReason": "end_turn" },
        }),
    ];
    let mut drained = DrainedPromptTurn::default();
    let mut pump = |_, _: &str, _: &Value| Ok(None);
    for frame in frames {
        drained
            .handle_frame(&frame.to_string(), PROMPT_ID, None, &mut pump)
            .expect("frame");
    }

    let turn = AgentTurn {
        assistant_text: drained.assistant_text.clone(),
        completed: drained.completed,
        incomplete_reason: drained.incomplete_reason.clone(),
        terminal_outcome: drained.terminal_outcome.clone(),
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    assert_eq!(value["terminal"], terminal);
    assert_eq!(value["completed"], json!(false));
    assert_eq!(
        value["incomplete_reason"],
        json!("agent_terminal_policy_stop")
    );
}

#[test]
fn typed_natural_terminal_survives_a_later_budget_event() {
    const PROMPT_ID: u64 = 42;
    let terminal = json!({
        "kind": "natural",
        "reason": "sentinel",
        "owner": "agent",
    });
    let frames = [
        json!({
            "jsonrpc": "2.0",
            "method": "_harn/agentEvent",
            "params": {
                "sessionId": "sess-terminal-budget",
                "kind": "typed_checkpoint",
                "checkpoint": {
                    "schema": "harn.agent_terminal.v1",
                    "terminal": terminal,
                },
            },
        })
        .to_string(),
        assistant_chunk_frame("sess-terminal-budget", "Verified answer."),
        budget_exhausted_frame("sess-terminal-budget", "max_iterations", 0.02),
    ];
    let mut drained = DrainedPromptTurn::default();
    let mut pump = |_, _: &str, _: &Value| Ok(None);
    for frame in frames {
        match drained
            .handle_frame(&frame, PROMPT_ID, None, &mut pump)
            .expect("frame")
        {
            FrameStep::BudgetExhausted(status) => drained.finish_budget_exhausted(status),
            FrameStep::Continue => {}
            FrameStep::Completed
            | FrameStep::Response { .. }
            | FrameStep::ErrorResponse { .. }
            | FrameStep::TurnState(_) => panic!("the fixture sends no response or turn state"),
        }
    }

    assert!(drained.completed);
    assert_eq!(drained.assistant_text, "Verified answer.");
    assert_eq!(drained.terminal_outcome, Some(terminal));
    assert_eq!(
        drained
            .budget_exhausted
            .as_ref()
            .and_then(|status| status.kind.as_deref()),
        Some("max_iterations")
    );
}

#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn post_timeout_grace_preserves_typed_non_natural_terminal() {
    const PROMPT_ID: u64 = 43;
    let terminal = json!({
        "kind": "policy_stop",
        "reason": "post_turn_stop",
        "owner": "policy",
    });
    let checkpoint = json!({
        "jsonrpc": "2.0",
        "method": "_harn/agentEvent",
        "params": {
            "sessionId": "sess-terminal",
            "kind": "typed_checkpoint",
            "checkpoint": {
                "schema": "harn.agent_terminal.v1",
                "terminal": terminal,
            },
        },
    })
    .to_string();
    let response = json!({
        "jsonrpc": "2.0",
        "id": PROMPT_ID,
        "result": { "stopReason": "end_turn" },
    })
    .to_string();
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<String>();

    let drain = tokio::task::spawn(async move {
        let mut drained = DrainedPromptTurn::default();
        drain_after_inactivity_timeout_uncontrolled(
            &mut rx,
            PROMPT_ID,
            Duration::from_secs(3),
            None,
            &mut drained,
            |_, _: &str, _: &Value| Ok(None),
        )
        .await
        .expect("post-timeout drain");
        drained
    });

    tokio::task::yield_now().await;
    tokio::time::advance(Duration::from_secs(1)).await;
    tx.send(checkpoint).expect("send terminal checkpoint");
    tx.send(response).expect("send terminal response");

    let drained = drain.await.expect("join drain");
    assert!(!drained.completed, "a policy stop must remain incomplete");
    assert_eq!(
        drained.incomplete_reason.as_deref(),
        Some("agent_terminal_policy_stop")
    );
    assert_eq!(drained.terminal_outcome, Some(terminal));
    assert_eq!(
        drained.prompt_result,
        Some(json!({ "stopReason": "end_turn" }))
    );
}

#[tokio::test(flavor = "current_thread")]
async fn post_timeout_prompt_error_preserves_partial_turn_evidence() {
    const PROMPT_ID: u64 = 47;
    let mut drained = DrainedPromptTurn::default();
    let mut pump = |_, _: &str, _: &Value| Ok(None);
    drained
        .handle_frame(
            &json!({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess-error",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": { "type": "text", "text": "partial answer" },
                    },
                },
            })
            .to_string(),
            PROMPT_ID,
            None,
            &mut pump,
        )
        .expect("partial assistant frame");

    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<String>();
    tx.send(
        json!({
            "jsonrpc": "2.0",
            "id": PROMPT_ID,
            "error": {
                "code": -32000,
                "message": "prompt failed",
                "data": {
                    "schema": "harn.acp.prompt_error.v1",
                    "terminalClass": "tool_policy_rejected",
                },
            },
        })
        .to_string(),
    )
    .expect("send prompt error");
    drop(tx);

    let error = drain_after_inactivity_timeout_uncontrolled(
        &mut rx,
        PROMPT_ID,
        Duration::from_secs(3),
        None,
        &mut drained,
        |_, _: &str, _: &Value| Ok(None),
    )
    .await
    .expect_err("typed prompt error must remain an error");
    let mut prompt_error = error
        .downcast::<PromptResponseError>()
        .expect("prompt response error");
    let mut pending = *prompt_error
        .pending_drained
        .take()
        .expect("partial reducer state");
    pending.acc.apply(
        RenderEvent::Notification {
            method: burin_tui_protocol::method::HARN_AGENT_EVENT.into(),
            params: json!({
                "sessionId":"loop-error", "kind":"provider_usage",
                "run_usage": {
                    "run_id":"failed-run", "parent_session_id":"", "lineage_known":true,
                    "provider_call_count":2, "input_tokens":10, "output_tokens":2,
                    "cost_usd":0.125, "known_cost_usd":0.125, "unpriced_calls":0,
                    "usage_unknown_calls":0, "cache_read_tokens":0, "cache_write_tokens":0
                }
            }),
        },
        None,
    );
    // A risky command approved before the prompt failed: its reason must still
    // reach the receipt on this error path (bc#9634 review).
    pending.host_requests.push(
        super::host_request::HostRequestRecord::from_frame(
            "host/call",
            &json!({"name": "permission.request"}),
        )
        .expect("permission request record"),
    );
    let turn = finish_agent_turn(
        pending,
        AgentTurnContext {
            local_preview: false,
            runtime_result: None,
            pipeline_root: None,
            resolved_flags: None,
            feature_audit: None,
            peer_coordination: None,
            abandonment: None,
            completion_receipt: None,
            context_assembly: None,
            control_requests: vec!["session/prompt".to_string()],
            control_events: None,
            permission_verdicts: vec![json!({
                "approved": true,
                "reason": "outside the authorized workspace envelope: git_force_push",
            })],
            session_id: "sess-error".to_string(),
            session_projection: None,
            session_mode_id: Some("code".to_string()),
            wall_clock_ms: 37,
            prompt_started_at: None,
        },
    );

    assert_eq!(turn.assistant_text, "partial answer");
    assert_eq!(turn.assistant_messages, vec!["partial answer"]);
    assert_eq!(turn.wall_clock_ms, 37);
    assert_eq!(
        turn.physical_usage
            .as_ref()
            .unwrap()
            .checkpoint
            .provider_calls,
        2
    );
    assert_eq!(
        turn.direct_physical_usage
            .as_ref()
            .unwrap()
            .checkpoint
            .totals
            .cost_usd,
        0.125
    );
    let verdict = turn.host_requests[0]
        .permission
        .as_ref()
        .expect("the failed turn keeps the permission verdict");
    assert!(verdict.approved);
    assert!(verdict
        .reason
        .as_deref()
        .unwrap_or("")
        .contains("git_force_push"));
    assert_eq!(
        prompt_error.data,
        Some(json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "tool_policy_rejected",
        }))
    );
}

/// The dogfood shape: the agent finishes, writes its final report, and only
/// THEN does a stray empty actor call seal a `provider_error` terminal. Two
/// real runs with verified patches on disk were recorded `completed: false`
/// this way. The frames here are in the order the driver saw them.
#[test]
fn a_terminal_sealed_after_the_final_report_annotates_instead_of_failing_the_turn() {
    const PROMPT_ID: u64 = 43;
    let terminal = json!({
        "kind": "provider_error",
        "reason": "empty_generation",
        "owner": "provider",
    });
    let frames = [
        assistant_chunk_frame("sess-late-terminal", "Done. Patched and verified."),
        json!({
            "jsonrpc": "2.0",
            "method": "_harn/agentEvent",
            "params": {
                "sessionId": "sess-late-terminal",
                "kind": "typed_checkpoint",
                "checkpoint": {
                    "schema": "harn.agent_terminal.v1",
                    "terminal": terminal,
                },
            },
        })
        .to_string(),
        json!({
            "jsonrpc": "2.0",
            "id": PROMPT_ID,
            "result": { "stopReason": "end_turn" },
        })
        .to_string(),
    ];
    let mut drained = DrainedPromptTurn::default();
    let mut pump = |_, _: &str, _: &Value| Ok(None);
    for frame in frames {
        drained
            .handle_frame(&frame, PROMPT_ID, None, &mut pump)
            .expect("frame");
    }

    assert!(
        drained.acc.terminal_sealed_after_response,
        "the terminal arrived after the final response"
    );
    assert!(drained.completed, "a finished turn is not incomplete");
    assert_eq!(drained.incomplete_reason, None);
    assert_eq!(
        drained.late_terminal.as_deref(),
        Some("agent_terminal_provider_error"),
        "the late terminal is still reported, it just did not decide"
    );

    let turn = AgentTurn {
        assistant_text: drained.assistant_text.clone(),
        completed: drained.completed,
        incomplete_reason: drained.incomplete_reason.clone(),
        late_terminal: drained.late_terminal.clone(),
        terminal_outcome: drained.terminal_outcome.clone(),
        terminal_sealed_after_response: drained.acc.terminal_sealed_after_response,
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    assert_eq!(value["completed"], json!(true));
    assert_eq!(
        value["late_terminal"],
        json!("agent_terminal_provider_error")
    );
}

/// The negative control for the test above, at the same level.
///
/// Without it that test can pass for the wrong reason: a `completed` field that
/// is always true satisfies it exactly as well as one that reads the ordering.
/// So this replays the SAME terminal kind, from the same owner, with the same
/// reason and the same `end_turn` stop, and changes ONE thing — the agent never
/// delivered a final response. The envelope must read `completed: false` and
/// must name the terminal as the reason rather than filing it as a late
/// annotation, because with no response there is no competing account of the
/// turn for the terminal to annotate.
#[test]
fn the_same_terminal_without_a_final_response_reads_incomplete_in_the_envelope() {
    const PROMPT_ID: u64 = 44;
    let terminal = json!({
        "kind": "provider_error",
        "reason": "empty_generation",
        "owner": "provider",
    });
    let frames = [
        json!({
            "jsonrpc": "2.0",
            "method": "_harn/agentEvent",
            "params": {
                "sessionId": "sess-no-response",
                "kind": "typed_checkpoint",
                "checkpoint": {
                    "schema": "harn.agent_terminal.v1",
                    "terminal": terminal,
                },
            },
        })
        .to_string(),
        json!({
            "jsonrpc": "2.0",
            "id": PROMPT_ID,
            "result": { "stopReason": "end_turn" },
        })
        .to_string(),
    ];
    let mut drained = DrainedPromptTurn::default();
    let mut pump = |_, _: &str, _: &Value| Ok(None);
    for frame in frames {
        drained
            .handle_frame(&frame, PROMPT_ID, None, &mut pump)
            .expect("frame");
    }

    assert!(
        !drained.acc.terminal_sealed_after_response,
        "there was no response for the terminal to follow"
    );
    assert!(!drained.completed);
    assert_eq!(
        drained.incomplete_reason.as_deref(),
        Some("agent_terminal_provider_error")
    );
    assert_eq!(
        drained.late_terminal, None,
        "a terminal that decided the turn is not a late annotation"
    );

    let turn = AgentTurn {
        assistant_text: drained.assistant_text.clone(),
        completed: drained.completed,
        incomplete_reason: drained.incomplete_reason.clone(),
        late_terminal: drained.late_terminal.clone(),
        terminal_outcome: drained.terminal_outcome.clone(),
        terminal_sealed_after_response: drained.acc.terminal_sealed_after_response,
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    assert_eq!(value["completed"], json!(false));
    assert_eq!(
        value["incomplete_reason"],
        json!("agent_terminal_provider_error")
    );
    assert_eq!(value["late_terminal"], Value::Null);
}

/// The fidelity-2 `go-feat` shape, replayed.
///
/// That trial recorded `budget_exhausted.kind = "max_iterations"` beside
/// `prompt_result: null`, `terminal: null` and `final_stop_reason: completed`:
/// the driver broke out of the drain on the streaming budget frame, so the
/// loop's own terminal never reached the artifact and an iteration cut read as
/// a clean finish. Draining past the frame is what puts the typed terminal and
/// the prompt response back on the turn.
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn a_budget_cut_records_the_terminal_that_names_it() {
    const PROMPT_ID: u64 = 71;
    let terminal = json!({
        "kind": "policy_budget",
        "reason": "max_iterations",
        "owner": "policy",
    });
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<String>();
    let drain = tokio::task::spawn(async move {
        drain_prompt_turn_uncontrolled(
            &mut rx,
            PROMPT_ID,
            std::time::Duration::from_secs(180),
            None,
            None,
            |_id, _method, _params: &Value| Ok(()),
        )
        .await
    });

    // Exactly the fidelity-2 order: the budget frame arrives first, and the
    // paperwork the old code discarded follows it.
    tx.send(budget_exhausted_frame("sess-cut", "max_iterations", 0.0))
        .expect("budget frame");
    tx.send(
        json!({
            "jsonrpc": "2.0",
            "method": "_harn/agentEvent",
            "params": {
                "sessionId": "sess-cut",
                "kind": "typed_checkpoint",
                "checkpoint": {
                    "schema": "harn.agent_terminal.v1",
                    "terminal": terminal,
                },
            },
        })
        .to_string(),
    )
    .expect("terminal frame");
    tx.send(
        json!({
            "jsonrpc": "2.0",
            "id": PROMPT_ID,
            "result": { "stopReason": "end_turn" },
        })
        .to_string(),
    )
    .expect("prompt response");
    drop(tx);

    let drained = drain.await.expect("join").expect("drain");

    // The three fields that were null on the real artifact.
    assert_eq!(drained.terminal_outcome, Some(terminal.clone()));
    assert!(
        drained.prompt_result.is_some(),
        "the prompt response must survive the budget frame"
    );
    assert_eq!(
        drained
            .budget_exhausted
            .as_ref()
            .and_then(|status| status.kind.as_deref()),
        Some("max_iterations")
    );

    // The terminal decides: a policy budget sealed before any final response
    // ends the turn, and it says so by name.
    assert!(!drained.completed, "a ceiling stop did not finish the turn");
    assert_eq!(
        drained.incomplete_reason.as_deref(),
        Some("agent_terminal_policy_budget")
    );
    assert_eq!(
        drained.late_terminal, None,
        "nothing to annotate: the terminal decided"
    );

    let turn = AgentTurn {
        session_id: "sess-cut".to_string(),
        completed: drained.completed,
        incomplete_reason: drained.incomplete_reason.clone(),
        terminal_outcome: drained.terminal_outcome.clone(),
        budget_exhausted: drained.budget_exhausted.clone(),
        ..Default::default()
    };
    let mut value = agent_turn_to_value(&turn, "task");
    let root = tempfile::tempdir().expect("record directory");
    let path = root.path().join("selected.json");
    let mut record = burin_tui_engine::RunRecord {
        id: turn.session_id.clone(),
        ..Default::default()
    };
    record.metadata.insert(
        "adaptive_budget".to_string(),
        json!({
            "mode": "adaptive", "initial": 24, "max": 96, "final_limit": 24,
            "extensions_used": 0,
            "decisions": [{"iteration": 24, "action": "stop", "old_limit": 24,
                "new_limit": 24, "reason": "no_net_advance", "status": "stopped"}],
        }),
    );
    record.metadata.insert(
        "terminal".to_string(),
        turn.terminal_outcome.clone().unwrap(),
    );
    std::fs::write(&path, serde_json::to_vec(&record).unwrap()).unwrap();
    crate::budget_attribution::complete_from_run_record(&mut value, &path, &turn.session_id);
    assert_eq!(value["terminal"]["reason"], json!("max_iterations"));
    assert_eq!(value["budget_exhausted"]["kind"], json!("max_iterations"));
    assert_eq!(
        value["cut_attribution"],
        json!("harness_cut:iteration_floor")
    );
    assert_eq!(value["budget_decisions_source"], json!("harn_run_record"));
    assert_eq!(
        value["budget_decisions"][0]["reason"],
        json!("no_net_advance")
    );
}

/// The matched pair for the case above.
///
/// Same budget frame, but the agent delivered a real final response before the
/// terminal was sealed. Order decides: the turn finished, and the budget
/// terminal only annotates it. Without this pair the fix above would be free to
/// fail every turn that merely touched a ceiling.
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn a_budget_terminal_after_a_final_response_only_annotates() {
    const PROMPT_ID: u64 = 72;
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<String>();
    let drain = tokio::task::spawn(async move {
        drain_prompt_turn_uncontrolled(
            &mut rx,
            PROMPT_ID,
            std::time::Duration::from_secs(180),
            None,
            None,
            |_id, _method, _params: &Value| Ok(()),
        )
        .await
    });

    tx.send(budget_exhausted_frame("sess-late", "max_iterations", 0.0))
        .expect("budget frame");
    tx.send(assistant_chunk_frame(
        "sess-late",
        "Implemented and verified.",
    ))
    .expect("final response");
    tx.send(
        json!({
            "jsonrpc": "2.0",
            "method": "_harn/agentEvent",
            "params": {
                "sessionId": "sess-late",
                "kind": "typed_checkpoint",
                "checkpoint": {
                    "schema": "harn.agent_terminal.v1",
                    "terminal": {
                        "kind": "policy_budget",
                        "reason": "max_iterations",
                        "owner": "policy",
                    },
                },
            },
        })
        .to_string(),
    )
    .expect("late terminal");
    tx.send(
        json!({
            "jsonrpc": "2.0",
            "id": PROMPT_ID,
            "result": { "stopReason": "end_turn" },
        })
        .to_string(),
    )
    .expect("prompt response");
    drop(tx);

    let drained = drain.await.expect("join").expect("drain");
    assert!(drained.completed, "the agent delivered its final response");
    assert_eq!(drained.incomplete_reason, None);
    assert_eq!(
        drained.late_terminal.as_deref(),
        Some("agent_terminal_policy_budget"),
        "the ceiling is recorded, not used to fail a finished turn"
    );
    assert_eq!(drained.assistant_text, "Implemented and verified.");
}
