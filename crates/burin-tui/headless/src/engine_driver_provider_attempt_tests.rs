//! Provider-call evidence projected through the headless usage envelope.

use super::*;
use serde_json::json;

#[test]
fn local_preview_is_not_a_provider_request_but_streamed_output_is() {
    let mut turn = AgentTurn {
        assistant_text: "Locally rendered task preview".into(),
        ttft_ms: Some(1),
        local_preview: true,
        ..Default::default()
    };
    assert_eq!(
        agent_turn_to_value(&turn, "task")["usage"]["llm_call_attempts"],
        json!(0)
    );
    turn.local_preview = false;
    assert_eq!(
        agent_turn_to_value(&turn, "task")["usage"]["llm_call_attempts"],
        json!(1)
    );
}

#[test]
fn failed_provider_call_log_is_a_headless_attempt_without_output() {
    let mut acc = TurnAccumulator::default();
    let frame = json!({
        "jsonrpc": "2.0",
        "method": "_harn/agentEvent",
        "params": {
            "sessionId": "sess-error",
            "kind": "llm_call_log",
            "provider": "openai",
            "model": "gpt-oss-120b",
            "status": "invalid_request",
            "iteration": 0,
            "attempt": 1,
        },
    });
    acc.apply_frame(&frame.to_string(), None);

    let turn = AgentTurn {
        assistant_text: String::new(),
        llm_call_count: acc.llm_call_count,
        iteration_attempts: acc.iteration_attempts,
        provider_attempts: acc.provider_attempts(),
        provider_call_attempts: acc.physical_provider_call_attempts,
        ..Default::default()
    };
    let usage = agent_turn_to_value(&turn, "task")["usage"].clone();
    assert_eq!(
        usage["llm_calls"],
        json!(0),
        "the provider returned no response"
    );
    assert_eq!(usage["llm_call_attempts"], json!(1));
    assert_eq!(
        usage["provider_call_attempts"][0],
        json!({
            "requested_provider": "openai",
            "requested_model": "gpt-oss-120b",
            "status": "invalid_request",
            "iteration": 0,
            "attempt": 1,
        })
    );
}

#[test]
fn successful_provider_call_log_keeps_requested_route_distinct_from_served_identity() {
    let mut acc = TurnAccumulator::default();
    let frame = json!({
        "jsonrpc": "2.0",
        "method": "_harn/agentEvent",
        "params": {
            "sessionId": "sess-success",
            "kind": "llm_call_log",
            "provider": "openai",
            "model": "gpt-oss-120b",
            "status": "ok",
            "iteration": 0,
            "attempt": 1,
        },
    });
    acc.apply_frame(&frame.to_string(), None);

    let turn = AgentTurn {
        provider_attempts: acc.provider_attempts(),
        provider_call_attempts: acc.physical_provider_call_attempts,
        ..Default::default()
    };
    let usage = agent_turn_to_value(&turn, "task")["usage"].clone();
    assert_eq!(usage["llm_call_attempts"], json!(1));
    assert_eq!(
        usage["provider_call_attempts"][0]["requested_model"],
        json!("gpt-oss-120b")
    );
    assert!(
        usage["provider_call_attempts"][0]
            .get("served_model")
            .is_none(),
        "a requested route is not a claim about response identity"
    );
}

#[test]
fn iteration_start_without_provider_call_log_does_not_count_preflight_as_dispatch() {
    let mut acc = TurnAccumulator::default();
    let frame = json!({
        "jsonrpc": "2.0",
        "method": "_harn/agentEvent",
        "params": {
            "sessionId": "sess-preflight",
            "kind": "iteration_start",
            "iteration": 0,
        },
    });
    acc.apply_frame(&frame.to_string(), None);

    let turn = AgentTurn {
        llm_call_count: acc.llm_call_count,
        iteration_attempts: acc.iteration_attempts,
        provider_attempts: acc.provider_attempts(),
        provider_call_attempts: acc.physical_provider_call_attempts,
        ..Default::default()
    };
    let usage = agent_turn_to_value(&turn, "task")["usage"].clone();
    assert_eq!(usage["iteration_attempts"], json!(1));
    assert_eq!(
        usage["llm_call_attempts"],
        json!(0),
        "iteration_start can precede dispatch and must not prove a provider call"
    );
    assert!(usage.get("provider_call_attempts").is_none());
}
