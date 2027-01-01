//! Frame builders and drain helpers shared by the driver's test modules.
//!
//! One owner, so the behavior tests and the golden suite cannot drift apart
//! on what a given wire frame looks like.

use super::*;
use serde_json::json;

use tokio::sync::mpsc;

pub(crate) use burin_tui_util::test_env::EnvGuard;

/// Ledger totals with no unpriced call.
pub(crate) fn priced_totals(
    input: u64,
    output: u64,
    read: u64,
    write: u64,
    cost: f64,
) -> UsageTotals {
    UsageTotals {
        input_tokens: input,
        output_tokens: output,
        cache_read_tokens: read,
        cache_write_tokens: write,
        cost_usd: cost,
        ..Default::default()
    }
}

/// A typed `progress` update: one step of work, which restarts the limit.
pub(crate) fn heartbeat_frame(session_id: &str, iteration: usize) -> String {
    session_update_frame(
        session_id,
        json!({
            "sessionUpdate": "progress",
            "_meta": { "harn": { "phase": "step", "message": format!("step {iteration}") } },
        }),
    )
}

pub(crate) fn session_update_frame(session_id: &str, update: Value) -> String {
    json!({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": { "sessionId": session_id, "update": update },
    })
    .to_string()
}

/// The terminal JSON-RPC response to a `session/prompt` (id-correlated).
pub(crate) fn prompt_response_frame(prompt_id: u64) -> String {
    json!({
        "jsonrpc": "2.0",
        "id": prompt_id,
        "result": { "stopReason": "end_turn" },
    })
    .to_string()
}

/// A `_harn/agentEvent` notification carrying a `budget_exhausted` event.
pub(crate) fn budget_exhausted_frame(session_id: &str, budget_kind: &str, cost_usd: f64) -> String {
    json!({
        "jsonrpc": "2.0",
        "method": "_harn/agentEvent",
        "params": {
            "sessionId": session_id,
            "kind": "budget_exhausted",
            "budgetKind": budget_kind,
            "costUsd": cost_usd,
            "limit": budget_kind,
            "limitValue": 1.25,
            "projectedCostUsd": 0.75,
            "sessionCostUsd": 0.69,
            "projectedInputTokens": 12000,
            "projectedOutputTokens": 4000,
            "provider": "openai",
            "model": "gpt-5.6-sol",
        },
    })
    .to_string()
}

/// Run the driver's two-phase drain over a synthetic frame stream exactly as
/// [`run_agent_turn`] does: stream the turn, and if it tripped the bare
/// `inactivity_timeout` arm, fall through to the bounded post-timeout drain.
///
/// `entered_phase_two` is signalled the moment the post-timeout drain is
/// about to start its first `recv`, so a test can deterministically deliver a
/// boundary frame *into* the grace window rather than racing it against the
/// phase-1 timeout (virtual time advances do not pre-empt a pending `recv`).
pub(crate) async fn drain_with_post_timeout(
    rx: &mut mpsc::UnboundedReceiver<String>,
    prompt_id: u64,
    liveness: Duration,
    grace: Duration,
    entered_phase_two: tokio::sync::oneshot::Sender<()>,
) -> DrainedPromptTurn {
    let mut out = drain_prompt_turn_uncontrolled(
        rx,
        prompt_id,
        liveness,
        None,
        None,
        |_id, _method, _params| Ok(()),
    )
    .await
    .expect("drain");
    if out.incomplete_reason.as_deref() == Some("inactivity_timeout") {
        let _ = entered_phase_two.send(());
        drain_after_inactivity_timeout_uncontrolled(
            rx,
            prompt_id,
            grace,
            None,
            &mut out,
            |_id, _method, _params| Ok(None),
        )
        .await
        .expect("post-timeout drain");
    }
    out
}

pub(crate) async fn drain_after_inactivity_timeout_uncontrolled(
    frames: &mut mpsc::UnboundedReceiver<String>,
    prompt_id: u64,
    grace: Duration,
    turn_start: Option<tokio::time::Instant>,
    out: &mut DrainedPromptTurn,
    pump_host_request: impl FnMut(Value, &str, &Value) -> anyhow::Result<Option<Value>>,
) -> anyhow::Result<()> {
    let mut plan = ControlPlan::default();
    let deliveries = SharedDeliveries::default();
    let mut controls = ControlDispatch::new(&mut plan, &deliveries, |_| {
        unreachable!("an empty control plan never yields a due event")
    });
    drain_after_inactivity_timeout(
        frames,
        prompt_id,
        grace,
        turn_start,
        out,
        &mut controls,
        &mut StopWatch::disabled(),
        pump_host_request,
    )
    .await
}

pub(crate) fn tool_call_frame(session_id: &str, tool_call_id: &str, tool_name: &str) -> String {
    tool_call_frame_with_raw_input(session_id, tool_call_id, tool_name, None)
}

pub(crate) fn tool_call_frame_with_raw_input(
    session_id: &str,
    tool_call_id: &str,
    tool_name: &str,
    raw_input: Option<Value>,
) -> String {
    let mut update = json!({
        "sessionUpdate": "tool_call",
        "toolCallId": tool_call_id,
        "title": tool_name,
        "status": "pending",
    });
    if let Some(input) = raw_input {
        update["rawInput"] = input;
    }
    json!({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": session_id,
            "update": update,
        },
    })
    .to_string()
}

pub(crate) fn tool_call_update_frame(
    session_id: &str,
    tool_call_id: &str,
    tool_name: Option<&str>,
    status: &str,
) -> String {
    tool_call_update_frame_with_raw_payloads(
        session_id,
        tool_call_id,
        tool_name,
        status,
        None,
        None,
    )
}

pub(crate) fn tool_call_update_frame_with_raw_payloads(
    session_id: &str,
    tool_call_id: &str,
    tool_name: Option<&str>,
    status: &str,
    raw_input: Option<Value>,
    raw_output: Option<Value>,
) -> String {
    let mut update = json!({
        "sessionUpdate": "tool_call_update",
        "toolCallId": tool_call_id,
        "status": status,
    });
    if let Some(name) = tool_name {
        update["title"] = json!(name);
    }
    if let Some(input) = raw_input {
        update["rawInput"] = input;
    }
    if let Some(output) = raw_output {
        update["rawOutput"] = output;
    }
    json!({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": session_id,
            "update": update,
        },
    })
    .to_string()
}

/// A `_harn/agentEvent` notification carrying an `iteration_start` event —
/// the loop opened an iteration (a provider call attempt) carrying the
/// zero-based loop index. Emitted before any `iteration_end`.
pub(crate) fn iteration_start_event_frame(session_id: &str, iteration: u64) -> String {
    json!({
        "jsonrpc": "2.0",
        "method": "_harn/agentEvent",
        "params": {
            "sessionId": session_id,
            "kind": "iteration_start",
            "iteration": iteration,
        },
    })
    .to_string()
}

/// An `iteration_end` carrying Harn's run ledger: every value is the run's
/// cumulative total so far, as `iteration_info.run_usage` reports it.
pub(crate) fn iteration_end_event_frame(
    session_id: &str,
    provider_call_count: u64,
    cost_usd: f64,
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
) -> String {
    json!({
        "jsonrpc": "2.0",
        "method": "_harn/agentEvent",
        "params": {
            "sessionId": session_id,
            "kind": "iteration_end",
            "iterationInfo": {
                "run_usage": {
                    "provider_call_count": provider_call_count,
                    "cost_usd": cost_usd,
                    "known_cost_usd": cost_usd,
                    "input_tokens": input_tokens,
                    "output_tokens": output_tokens,
                    "cache_read_tokens": cache_read_tokens,
                    "cache_write_tokens": cache_write_tokens,
                },
            },
        },
    })
    .to_string()
}

/// A streamed assistant-text chunk frame.
pub(crate) fn assistant_chunk_frame(session_id: &str, text: &str) -> String {
    json!({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": session_id,
            "update": {
                "sessionUpdate": "agent_message_chunk",
                "content": { "type": "text", "text": text },
            },
        },
    })
    .to_string()
}

pub(crate) fn call_progress_frame(session_id: &str, content: Value) -> String {
    json!({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": session_id,
            "update": {
                "sessionUpdate": "call_progress",
                "content": content,
            },
        },
    })
    .to_string()
}

pub(crate) fn stance_transition_frame(
    session_id: &str,
    phase: &str,
    escape_tool: &str,
    allowed_tools: &[&str],
    reason: &str,
) -> String {
    json!({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": session_id,
            "update": {
                "sessionUpdate": "stance_transition",
                "_meta": {
                    "harn": {
                        "phase": phase,
                        "escapeTool": escape_tool,
                        "allowedTools": allowed_tools,
                        "reason": reason,
                    },
                },
            },
        },
    })
    .to_string()
}

pub(crate) fn skill_activated_frame(
    session_id: &str,
    name: &str,
    iteration: u64,
    reason: &str,
) -> String {
    json!({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": session_id,
            "update": {
                "sessionUpdate": "skill_activated",
                "_meta": {
                    "harn": {
                        "skillName": name,
                        "iteration": iteration,
                        "reason": reason,
                    },
                },
            },
        },
    })
    .to_string()
}

pub(crate) fn skill_scope_tools_frame(
    session_id: &str,
    name: &str,
    allowed_tools: &[&str],
) -> String {
    json!({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": session_id,
            "update": {
                "sessionUpdate": "skill_scope_tools",
                "_meta": {
                    "harn": {
                        "skillName": name,
                        "allowedTools": allowed_tools,
                    },
                },
            },
        },
    })
    .to_string()
}

pub(crate) fn skill_state_checkpoint_frame(session_id: &str, states: Value) -> String {
    json!({
        "jsonrpc": "2.0",
        "method": "_harn/agentEvent",
        "params": {
            "sessionId": session_id,
            "kind": "typed_checkpoint",
            "checkpoint": {
                "schema": "burin.skill_state.v1",
                "kind": "skill_state",
                "states": states,
            },
        },
    })
    .to_string()
}

/// A `burin.host_check_progress.v1` sample from a project check Burin runs itself.
pub(crate) fn host_check_progress_frame(session_id: &str, phase: &str, elapsed_ms: u64) -> String {
    json!({
        "jsonrpc": "2.0",
        "method": "_harn/agentEvent",
        "params": {
            "sessionId": session_id,
            "kind": "typed_checkpoint",
            "checkpoint": {
                "schema": "burin.host_check_progress.v1",
                "session_id": session_id,
                "command": "make check",
                "phase": phase,
                "elapsed_ms": elapsed_ms,
                "limit_ms": 900_000,
                "output_bytes": 0,
                "new_output_bytes": 0,
            },
        },
    })
    .to_string()
}
