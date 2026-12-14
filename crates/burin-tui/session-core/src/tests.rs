use super::*;

fn agent_event(params: Value) -> RenderEvent {
    RenderEvent::Notification {
        method: method::HARN_AGENT_EVENT.to_string(),
        params,
    }
}

fn pipeline_log(message: impl Into<String>, fields: Option<Value>) -> RenderEvent {
    RenderEvent::PipelineLog {
        session_id: "session-1".to_string(),
        level: "warning".to_string(),
        message: message.into(),
        fields,
    }
}

#[test]
fn pipeline_logs_are_normalized_redacted_and_bounded() {
    let mut acc = TurnAccumulator::default();
    acc.apply(
        pipeline_log(
            "OPENAI_API_KEY=synthetic-secret-value",
            Some(json!({"api_key": "synthetic-field-secret"})),
        ),
        None,
    );

    assert_eq!(acc.pipeline_logs.len(), 1);
    assert_eq!(acc.pipeline_logs[0].level, "warn");
    assert_eq!(acc.pipeline_logs[0].message, "OPENAI_API_KEY=[redacted]");
    assert_eq!(
        acc.pipeline_logs[0].fields,
        Some(json!({"api_key": "[redacted]"}))
    );

    acc.apply(
        pipeline_log(
            "x".repeat(MAX_PIPELINE_LOG_MESSAGE_CHARS + 10),
            Some(json!({"payload": "x".repeat(MAX_PIPELINE_LOG_FIELDS_BYTES)})),
        ),
        None,
    );
    assert_eq!(
        acc.pipeline_logs[1].message.chars().count(),
        MAX_PIPELINE_LOG_MESSAGE_CHARS
    );
    assert_eq!(
        acc.pipeline_logs[1].fields.as_ref().unwrap()["truncated"],
        true
    );
    assert!(
        acc.pipeline_logs[1].fields.as_ref().unwrap()["original_bytes"]
            .as_u64()
            .is_some_and(|bytes| bytes > MAX_PIPELINE_LOG_FIELDS_BYTES as u64)
    );

    for index in 2..(MAX_PIPELINE_LOGS_PER_TURN + 4) {
        acc.apply(pipeline_log(format!("message-{index}"), None), None);
    }
    assert_eq!(acc.pipeline_logs.len(), MAX_PIPELINE_LOGS_PER_TURN);
    assert_eq!(acc.pipeline_logs_dropped, 4);
}

/// An `iteration_end` carrying Harn's cumulative run ledger after `calls`
/// provider calls. The per-iteration keys deliberately disagree with it, so a
/// host that still summed them would fail every assertion below.
fn iteration_end(
    calls: u64,
    cost_usd: f64,
    input: u64,
    output: u64,
    cread: u64,
    cwrite: u64,
) -> RenderEvent {
    agent_event(json!({
        "sessionId": "sess",
        "kind": "iteration_end",
        "iterationInfo": {
            "cost_usd": 77.0,
            "input_tokens": 7777,
            "output_tokens": 7777,
            "run_usage": {
                "provider_call_count": calls,
                "input_tokens": input,
                "output_tokens": output,
                "cache_read_tokens": cread,
                "cache_write_tokens": cwrite,
                "cost_usd": cost_usd,
                "known_cost_usd": cost_usd,
            },
            "cache_supported": false,
            "provider": "llamacpp",
            "model": "qwen3.6",
            "serving_base_url": "http://127.0.0.1:8080/v1",
        },
    }))
}

fn tool_call(id: &str, name: &str) -> RenderEvent {
    RenderEvent::ToolCall {
        session_id: "sess".into(),
        tool_call_id: id.into(),
        tool_name: name.into(),
        raw_input: None,
    }
}

fn tool_call_with_input(id: &str, name: &str, raw_input: Value) -> RenderEvent {
    RenderEvent::ToolCall {
        session_id: "sess".into(),
        tool_call_id: id.into(),
        tool_name: name.into(),
        raw_input: Some(raw_input),
    }
}

fn tool_update(id: &str, name: Option<&str>, status: &str) -> RenderEvent {
    RenderEvent::ToolCallUpdate {
        session_id: "sess".into(),
        tool_call_id: id.into(),
        tool_name: name.map(str::to_string),
        status: status.into(),
        raw_input: None,
        raw_output: None,
        error_category: None,
        mutation_status: None,
    }
}

fn tool_update_with_io(
    id: &str,
    name: Option<&str>,
    status: &str,
    raw_input: Option<Value>,
    raw_output: Option<Value>,
) -> RenderEvent {
    RenderEvent::ToolCallUpdate {
        session_id: "sess".into(),
        tool_call_id: id.into(),
        tool_name: name.map(str::to_string),
        status: status.into(),
        raw_input,
        raw_output,
        error_category: None,
        mutation_status: None,
    }
}

fn text(t: &str) -> RenderEvent {
    RenderEvent::AgentMessageChunk {
        session_id: "sess".into(),
        text: t.into(),
    }
}

#[test]
fn iteration_end_adopts_the_harn_run_ledger_without_summing() {
    let mut acc = TurnAccumulator::default();
    assert_eq!(
        acc.apply(iteration_end(1, 0.01, 100, 20, 4, 2), Some(100)),
        Reduction::Absorbed
    );
    assert_eq!(
        acc.apply(iteration_end(2, 0.03, 350, 25, 6, 3), Some(250)),
        Reduction::Absorbed
    );
    // Totals are the ledger's, not a sum of iteration events.
    assert_eq!(acc.usage_totals.input_tokens, 350);
    assert_eq!(acc.usage_totals.output_tokens, 25);
    assert_eq!(acc.usage_totals.cache_read_tokens, 6);
    assert_eq!(acc.usage_totals.cache_write_tokens, 3);
    assert_eq!(acc.usage_totals.cost_usd, 0.03);
    assert_eq!(acc.llm_call_count, 2);
    assert_eq!(acc.usage_checkpoints.len(), 2);
    assert_eq!(acc.usage_checkpoints[0].totals.input_tokens, 100);
    assert_eq!(acc.usage_checkpoints[0].llm_calls, 1);
    assert_eq!(acc.usage_checkpoints[0].elapsed_ms, 100);
    assert_eq!(
        acc.usage_checkpoints[0].serving_base_url.as_deref(),
        Some("http://127.0.0.1:8080/v1")
    );
    assert_eq!(
        acc.usage_checkpoints[0].provider.as_deref(),
        Some("llamacpp")
    );
    assert_eq!(acc.usage_checkpoints[0].model.as_deref(), Some("qwen3.6"));
    assert_eq!(acc.usage_checkpoints[0].cache_supported, Some(false));
    assert_eq!(acc.usage_checkpoints[1].totals, acc.usage_totals);
    assert_eq!(acc.usage_checkpoints[1].llm_calls, 2);
    assert_eq!(acc.usage_checkpoints[1].elapsed_ms, 250);
}

#[test]
fn a_preparatory_call_counts_toward_usage_from_the_first_iteration() {
    let mut acc = TurnAccumulator::default();
    // One classifier call ran before the loop opened, then one actor call.
    acc.apply(iteration_end(2, 0.02, 90, 10, 0, 0), None);
    assert_eq!(acc.llm_call_count, 1, "one completed loop call");
    assert_eq!(acc.usage_totals.input_tokens, 90);
    assert_eq!(acc.usage_totals.cost_usd, 0.02);
}

#[test]
fn provider_usage_reports_preparation_before_the_first_iteration() {
    let mut acc = TurnAccumulator::default();
    acc.apply(
        agent_event(json!({
            "sessionId": "sess",
            "kind": "provider_usage",
            "call_id": "preparation",
            "provider": "openai",
            "model": "model-1",
            "run_usage": {
                "run_id": "parent-run",
                "parent_session_id": "",
                "lineage_known": true,
                "provider_call_count": 1,
                "input_tokens": 10,
                "output_tokens": 2,
                "cache_read_tokens": 0,
                "cache_write_tokens": 0,
                "cost_usd": null,
                "known_cost_usd": 0.0,
                "unpriced_calls": 1,
                "usage_unknown_calls": 1
            }
        })),
        Some(100),
    );
    let spend = acc
        .live_spend_checkpoint()
        .expect("preparation reported usage");
    assert_eq!(spend.provider_calls, 1);
    assert_eq!(spend.totals.input_tokens, 10);
    assert!(spend.totals.cost_is_floor);
    assert_eq!(
        acc.llm_call_count, 0,
        "preparation is not an agent iteration"
    );
}

#[test]
fn live_spend_combines_the_parent_and_delegated_provider_ledgers() {
    let mut acc = TurnAccumulator::default();
    for (session, parent, calls, cost, known) in [
        ("sess", "", 1, Some(0.01), 0.01),
        ("sub_agent_session_reader", "sess", 2, None, 0.02),
    ] {
        acc.apply(
            agent_event(json!({
                "sessionId": session,
                "kind": "provider_usage",
                "call_id": "call",
                "model": "model-1",
                "run_usage": {
                    "run_id": session,
                    "parent_session_id": parent,
                    "lineage_known": true,
                    "provider_call_count": calls,
                    "input_tokens": 10,
                    "output_tokens": 2,
                    "cache_read_tokens": 0,
                    "cache_write_tokens": 0,
                    "cost_usd": cost,
                    "known_cost_usd": known,
                    "unpriced_calls": if cost.is_none() { 1 } else { 0 },
                    "usage_unknown_calls": if cost.is_none() { 1 } else { 0 }
                }
            })),
            None,
        );
    }
    let spend = acc
        .live_spend_checkpoint()
        .expect("both calls were observed");
    assert_eq!(spend.provider_calls, 3);
    assert!((spend.totals.cost_usd - 0.03).abs() < 1e-9);
    assert!(spend.totals.cost_is_floor);
    assert_eq!(acc.llm_call_count, 0);
}

#[test]
fn live_spend_keeps_custom_child_session_ids_separate() {
    let mut acc = TurnAccumulator::default();
    for (session, parent, calls, cost) in
        [("parent", "", 1, 0.01), ("custom-child", "parent", 2, 0.02)]
    {
        acc.apply(
            agent_event(json!({
                "sessionId": session,
                "kind": "provider_usage",
                "run_usage": {
                    "run_id": session,
                    "parent_session_id": parent,
                    "lineage_known": true,
                    "provider_call_count": calls,
                    "input_tokens": 10,
                    "output_tokens": 2,
                    "cache_read_tokens": 0,
                    "cache_write_tokens": 0,
                    "cost_usd": cost,
                    "known_cost_usd": cost,
                    "unpriced_calls": 0,
                    "usage_unknown_calls": 0
                }
            })),
            None,
        );
    }
    let spend = acc.live_spend_checkpoint().expect("two sessions reported");
    assert_eq!(spend.provider_calls, 3);
    assert!((spend.totals.cost_usd - 0.03).abs() < 1e-9);
    assert!(!spend.totals.cost_is_floor);
    let direct = acc.live_direct_usage_snapshot().expect("parent reported");
    assert_eq!(direct.checkpoint.provider_calls, 1);
    assert_eq!(direct.checkpoint.totals.cost_usd, 0.01);
    assert_eq!(direct.usage_unknown_calls, Some(0));
}

#[test]
fn live_spend_preserves_an_earlier_run_when_a_session_restarts() {
    let mut acc = TurnAccumulator::default();
    for (index, cost) in [0.01, 0.02].into_iter().enumerate() {
        acc.apply(
            agent_event(json!({
                "sessionId": "parent",
                "kind": "provider_usage",
                "run_usage": {
                    "run_id": format!("run-{index}"),
                    "parent_session_id": "",
                    "lineage_known": true,
                    "provider_call_count": 1,
                    "input_tokens": 10,
                    "output_tokens": 2,
                    "cache_read_tokens": 0,
                    "cache_write_tokens": 0,
                    "cost_usd": cost,
                    "known_cost_usd": cost,
                    "unpriced_calls": 0,
                    "usage_unknown_calls": 0
                }
            })),
            None,
        );
        if index == 0 {
            acc.begin_next_run();
        }
    }
    let spend = acc.live_spend_checkpoint().expect("both runs reported");
    assert_eq!(spend.provider_calls, 2);
    assert!((spend.totals.cost_usd - 0.03).abs() < 1e-9);
    assert!(!spend.totals.cost_is_floor);
    let direct = acc.live_direct_usage_snapshot().expect("both parent runs");
    assert_eq!(direct.checkpoint.provider_calls, 2);
    assert!((direct.checkpoint.totals.cost_usd - 0.03).abs() < 1e-9);
    assert_eq!(direct.usage_unknown_calls, Some(0));
}

#[test]
fn live_spend_does_not_treat_a_missing_session_as_a_measured_zero() {
    let mut acc = TurnAccumulator::default();
    acc.apply(
        agent_event(json!({
            "kind": "provider_usage",
            "run_usage": {
                "run_id": "run-1",
                "parent_session_id": "",
                "lineage_known": true,
                "provider_call_count": 1,
                "input_tokens": 1,
                "output_tokens": 1,
                "cache_read_tokens": 0,
                "cache_write_tokens": 0,
                "cost_usd": 0.01,
                "known_cost_usd": 0.01,
                "unpriced_calls": 0,
                "usage_unknown_calls": 0
            }
        })),
        None,
    );
    assert_eq!(acc.provider_usage_events, 1);
    assert!(acc.live_spend_checkpoint().is_none());
    acc.apply(
        agent_event(json!({
            "sessionId": "parent", "kind": "provider_usage",
            "run_usage": {
                "run_id": "run-1", "parent_session_id": "", "lineage_known": true,
                "provider_call_count": 1, "input_tokens": 1, "output_tokens": 1,
                "cache_read_tokens": 0, "cache_write_tokens": 0,
                "cost_usd": 0.01, "known_cost_usd": 0.01,
                "unpriced_calls": 0, "usage_unknown_calls": 0
            }
        })),
        None,
    );
    let spend = acc
        .live_spend_checkpoint()
        .expect("the second call is attributable");
    assert_eq!(spend.provider_calls, 1);
    assert!(
        spend.totals.cost_is_floor,
        "the missing identity keeps the subtotal incomplete"
    );
}

#[test]
fn live_spend_does_not_recount_a_replayed_provider_event() {
    let mut acc = TurnAccumulator::default();
    let mut event = json!({
        "sessionId": "parent",
        "kind": "provider_usage",
        "replayed": true,
        "run_usage": {
            "run_id": "run-1",
            "parent_session_id": "",
            "lineage_known": true,
            "provider_call_count": 1,
            "input_tokens": 1,
            "output_tokens": 1,
            "cache_read_tokens": 0,
            "cache_write_tokens": 0,
            "cost_usd": 0.01,
            "known_cost_usd": 0.01,
            "unpriced_calls": 0,
            "usage_unknown_calls": 0
        }
    });
    acc.apply(agent_event(event.clone()), None);
    assert!(acc.live_spend_checkpoint().is_none());
    event.as_object_mut().unwrap().remove("replayed");
    acc.apply(agent_event(event), None);
    assert_eq!(acc.provider_usage_events, 1);
    assert_eq!(acc.live_spend_checkpoint().unwrap().provider_calls, 1);
}

#[test]
fn live_spend_counts_a_call_with_an_unmeasured_run_identity_as_unpriced() {
    let mut acc = TurnAccumulator::default();
    acc.apply(
        agent_event(json!({
            "sessionId": "parent", "kind": "provider_usage",
            "run_usage": {
                "run_id": "", "parent_session_id": "", "lineage_known": false,
                "provider_call_count": 1, "input_tokens": 0, "output_tokens": 0,
                "cache_read_tokens": 0, "cache_write_tokens": 0,
                "cost_usd": null, "known_cost_usd": 0.0,
                "unpriced_calls": 1, "usage_unknown_calls": 1
            }
        })),
        None,
    );
    assert_eq!(acc.provider_usage_events, 1);
    assert!(acc.live_spend_checkpoint().is_none());
    assert_eq!(acc.observed_provider_requests(), None);
    assert_eq!(
        ModelReach::from_provider_requests(acc.observed_provider_requests()),
        ModelReach::Unknown
    );
}

#[test]
fn live_spend_marks_unknown_lineage_as_a_floor() {
    let mut acc = TurnAccumulator::default();
    acc.apply(
        agent_event(json!({
            "sessionId": "unknown-lineage",
            "kind": "provider_usage",
            "run_usage": {
                "run_id": "run-1",
                "parent_session_id": "",
                "lineage_known": false,
                "provider_call_count": 1,
                "input_tokens": 1,
                "output_tokens": 1,
                "cache_read_tokens": 0,
                "cache_write_tokens": 0,
                "cost_usd": 0.01,
                "known_cost_usd": 0.01,
                "unpriced_calls": 0,
                "usage_unknown_calls": 0
            }
        })),
        None,
    );
    let spend = acc
        .live_spend_checkpoint()
        .expect("provider usage was observed");
    assert!(spend.totals.cost_is_floor);
    assert_eq!(acc.observed_provider_requests(), Some(1));
}

#[test]
fn delegated_spend_before_a_parent_report_is_a_floor() {
    let mut acc = TurnAccumulator::default();
    acc.apply(
        agent_event(json!({
            "sessionId": "sub_agent_session_reader",
            "kind": "provider_usage",
            "call_id": "child-call",
            "run_usage": {
                "run_id": "child-run",
                "parent_session_id": "parent",
                "lineage_known": true,
                "provider_call_count": 1,
                "input_tokens": 1,
                "output_tokens": 1,
                "cache_read_tokens": 0,
                "cache_write_tokens": 0,
                "cost_usd": 0.01,
                "known_cost_usd": 0.01,
                "unpriced_calls": 0,
                "usage_unknown_calls": 0
            }
        })),
        None,
    );
    let spend = acc
        .live_spend_checkpoint()
        .expect("child call was observed");
    assert_eq!(spend.provider_calls, 1);
    assert!(
        spend.totals.cost_is_floor,
        "unreported parent usage is not a measured zero"
    );
}

#[test]
fn a_partial_ledger_with_a_priced_subtotal_is_still_a_floor() {
    let mut acc = TurnAccumulator::default();
    acc.apply(
        agent_event(json!({
            "sessionId": "sess",
            "kind": "iteration_end",
            "iterationInfo": {"run_usage": {
                "provider_call_count": 2,
                "input_tokens": 10,
                "output_tokens": 2,
                "cache_read_tokens": 0,
                "cache_write_tokens": 0,
                "cost_usd": 0.02,
                "known_cost_usd": 0.02,
                "unpriced_calls": 1
            }}
        })),
        None,
    );
    assert_eq!(acc.usage_totals.cost_usd, 0.02);
    assert!(
        acc.usage_totals.cost_is_floor,
        "a known subtotal is not the total"
    );
}

#[test]
fn an_unpriced_call_keeps_the_priced_cost_marked_as_a_floor() {
    let mut acc = TurnAccumulator::default();
    acc.apply(
        agent_event(json!({
            "sessionId": "sess",
            "kind": "iteration_end",
            "iterationInfo": {"run_usage": {
                "provider_call_count": 2, "input_tokens": 10, "output_tokens": 2,
                "cache_read_tokens": 0, "cache_write_tokens": 0,
                "cost_usd": null, "known_cost_usd": 0.02
            }},
        })),
        None,
    );
    assert_eq!(acc.usage_totals.cost_usd, 0.02);
    assert!(acc.usage_totals.cost_is_floor);
    acc.apply(iteration_end(3, 0.03, 20, 4, 0, 0), None);
    assert!(!acc.usage_totals.cost_is_floor);
}

#[test]
fn an_iteration_end_without_a_ledger_leaves_totals_unmeasured() {
    let mut acc = TurnAccumulator::default();
    acc.apply(
        agent_event(json!({
            "sessionId": "sess",
            "kind": "iteration_end",
            "iterationInfo": {"cost_usd": 9.9, "input_tokens": 999, "output_tokens": 999},
        })),
        None,
    );
    assert_eq!(acc.llm_call_count, 1);
    assert_eq!(acc.usage_totals, UsageTotals::default());
}

#[test]
fn provider_attempts_add_harn_retry_deltas_to_logical_calls() {
    let mut acc = TurnAccumulator::default();
    for calls in 1..=4 {
        acc.apply(iteration_end(calls, 0.01, 10, 2, 0, 0), None);
    }
    for attempts in [
        json!({
            "total": 3,
            "rate_limited": 2,
            "empty_completion": 0,
            "other": 0
        }),
        json!({
            "total": 2,
            "rate_limited": 0,
            "empty_completion": 1,
            "other": 0
        }),
    ] {
        acc.apply(
            agent_event(json!({
                "sessionId": "sess",
                "kind": "typed_checkpoint",
                "checkpoint": {
                    "schema": "burin.llm_provider_attempts.v1",
                    "provider_attempts": attempts,
                }
            })),
            None,
        );
    }

    assert_eq!(
        acc.provider_attempts(),
        Some(ProviderAttempts {
            total: 7,
            retries: 3,
            rate_limited: 2,
            empty_completion: 1,
            other: 0,
        })
    );
}

#[test]
fn goal_observations_preserve_live_runtime_order() {
    let mut acc = TurnAccumulator::default();
    for phase in ["before_loop", "after_loop"] {
        acc.apply(
            agent_event(json!({
                "sessionId": "sess",
                "kind": "typed_checkpoint",
                "checkpoint": {
                    "schema": "burin.session_goal_observation.v1",
                    "kind": "session_goal_observation",
                    "phase": phase,
                    "objective_digest": "aabbcc",
                    "generation": 1,
                }
            })),
            None,
        );
    }

    assert_eq!(acc.session_goal_observations.len(), 2);
    assert_eq!(acc.session_goal_observations[0].phase, "before_loop");
    assert_eq!(acc.session_goal_observations[1].phase, "after_loop");
    assert_eq!(
        acc.session_goal_observations[0].objective_digest,
        acc.session_goal_observations[1].objective_digest
    );
}

#[test]
fn clean_provider_calls_keep_sparse_attempts_contract() {
    let mut acc = TurnAccumulator::default();
    acc.apply(iteration_end(1, 0.01, 10, 2, 0, 0), None);
    assert_eq!(acc.provider_attempts(), None);
}

#[test]
fn iteration_start_counts_attempts_independently_of_completed_calls() {
    let mut acc = TurnAccumulator::default();
    acc.apply(
        agent_event(json!({ "sessionId": "sess", "kind": "iteration_start" })),
        None,
    );
    acc.apply(
        agent_event(json!({ "sessionId": "sess", "kind": "iteration_start" })),
        None,
    );
    acc.apply(iteration_end(1, 0.01, 10, 2, 0, 0), None);
    assert_eq!(acc.iteration_attempts, 2, "two openings");
    assert_eq!(acc.llm_call_count, 1, "one completion");
}

#[test]
fn failed_llm_call_log_counts_dispatch_without_response_output() {
    let mut acc = TurnAccumulator::default();
    acc.apply(
        agent_event(json!({
            "sessionId": "sess",
            "kind": "llm_call_log",
            "provider": "openai",
            "model": "gpt-oss-120b",
            "status": "invalid_request",
            "iteration": 0,
            "attempt": 1,
        })),
        None,
    );

    assert_eq!(acc.llm_call_count, 0, "no iteration completed");
    assert_eq!(acc.usage_llm_call_attempts(), 1);
    assert_eq!(acc.provider_call_attempts.len(), 1);
    assert_eq!(
        acc.provider_call_attempts[0].requested_model.as_deref(),
        Some("gpt-oss-120b")
    );
    assert_eq!(
        acc.provider_call_attempts[0].status.as_deref(),
        Some("invalid_request")
    );
}

#[test]
fn iteration_start_without_llm_call_log_is_not_provider_dispatch_evidence() {
    let mut acc = TurnAccumulator::default();
    acc.apply(
        agent_event(json!({ "sessionId": "sess", "kind": "iteration_start" })),
        None,
    );
    assert_eq!(
        acc.iteration_attempts, 1,
        "loop start remains separately visible"
    );
    assert_eq!(acc.usage_llm_call_attempts(), 0);
    assert!(acc.provider_call_attempts.is_empty());
    assert_eq!(acc.observed_provider_requests(), None);
    assert_eq!(
        ModelReach::from_provider_requests(acc.observed_provider_requests()),
        ModelReach::Unknown
    );
}

#[test]
fn delegated_provider_calls_are_accounted_without_changing_parent_metrics() {
    let mut acc = TurnAccumulator::default();
    for (session_id, status) in [
        ("sub_agent_session_left", "ok"),
        ("sub_agent_session_right", "invalid_request"),
        ("sess-parent", "ok"),
    ] {
        acc.apply(
            agent_event(json!({
                "sessionId": session_id, "kind": "llm_call_log", "provider": "openai",
                "model": "fixture", "status": status, "iteration": 0, "attempt": 1,
            })),
            None,
        );
    }
    acc.apply(iteration_end(1, 0.01, 10, 2, 0, 0), None);
    assert_eq!(acc.physical_provider_call_attempts.len(), 3);
    assert_eq!(
        acc.physical_provider_call_attempts[1].status.as_deref(),
        Some("invalid_request")
    );
    assert_eq!(acc.provider_call_attempts.len(), 1);
    assert_eq!(acc.llm_call_count, 1);
    assert_eq!(acc.usage_llm_call_attempts(), 1);
    assert_eq!(acc.usage_totals.input_tokens, 10);
}

#[test]
fn sub_agent_events_never_drive_top_level_metrics() {
    let mut acc = TurnAccumulator::default();
    acc.apply(
        agent_event(json!({
            "sessionId": "sub_agent_session_child",
            "kind": "iteration_end",
            "iterationInfo": { "cost_usd": 9.9, "input_tokens": 999, "output_tokens": 999 },
        })),
        None,
    );
    assert_eq!(
        acc.llm_call_count, 0,
        "child iteration must not inflate parent"
    );
    assert_eq!(acc.usage_totals.input_tokens, 0);
    // A child's budget exhaustion is contained; it is not surfaced.
    assert_eq!(
        acc.apply(
            agent_event(json!({
                "sessionId": "sub_agent_session_child",
                "kind": "budget_exhausted",
                "budgetKind": "llm_cost_usd",
            })),
            None,
        ),
        Reduction::Absorbed,
    );
}

#[test]
fn delegated_children_spend_is_attributed_per_model() {
    let child = |session: &str, model: &str, cost: f64| {
        agent_event(json!({
            "sessionId": session,
            "kind": "iteration_end",
            "iterationInfo": {
                "model": model,
                "run_usage": {
                    "provider_call_count": 1, "input_tokens": 100, "output_tokens": 10,
                    "cache_read_tokens": 0, "cache_write_tokens": 0,
                    "cost_usd": cost, "known_cost_usd": cost,
                },
            },
        }))
    };
    let mut acc = TurnAccumulator::default();
    // Each child reports its own cumulative ledger, so the latest replaces.
    acc.apply(
        child("sub_agent_session_reader-1", "gpt-6-luna", 0.01),
        None,
    );
    acc.apply(
        child("sub_agent_session_reader-1", "gpt-6-luna", 0.03),
        None,
    );
    acc.apply(
        child("sub_agent_session_reader-2", "gpt-6-luna", 0.02),
        None,
    );
    acc.apply(child("sub_agent_session_vote-1", "gpt-6.1-sol", 0.25), None);
    assert_eq!(
        acc.llm_call_count, 0,
        "children never count as parent calls"
    );
    let delegated = acc.delegated_usage.to_value();
    assert_eq!(delegated["sessions"], 3);
    assert_eq!(delegated["llm_calls"], 4);
    assert_eq!(delegated["input_tokens"], 300);
    assert!((delegated["cost_usd"].as_f64().unwrap() - 0.30).abs() < 1e-9);
    assert!(
        (delegated["by_model"]["gpt-6-luna"]["cost_usd"]
            .as_f64()
            .unwrap()
            - 0.05)
            .abs()
            < 1e-9
    );
    assert_eq!(delegated["by_model"]["gpt-6.1-sol"]["llm_calls"], 1);
    let (cost, floor) = acc.delegated_usage.cost_totals();
    assert!((cost - 0.30).abs() < 1e-9 && !floor);
    let mut models: Vec<&str> = acc.delegated_usage.requested_models().collect();
    models.sort_unstable();
    models.dedup();
    assert_eq!(models, ["gpt-6-luna", "gpt-6.1-sol"]);

    // An unpriced child makes the total unknown, never the priced floor.
    acc.apply(
        agent_event(json!({
            "sessionId": "sub_agent_session_vote-2",
            "kind": "iteration_end",
            "iterationInfo": {"model": "gpt-6.1-sol", "run_usage": {
                "provider_call_count": 1, "input_tokens": 1, "output_tokens": 1,
                "cache_read_tokens": 0, "cache_write_tokens": 0,
                "cost_usd": null, "known_cost_usd": 0.5,
            }},
        })),
        None,
    );
    let delegated = acc.delegated_usage.to_value();
    assert!(delegated["cost_usd"].is_null());
    assert!((delegated["known_cost_usd"].as_f64().unwrap() - 0.80).abs() < 1e-9);
    assert!(
        acc.delegated_usage.cost_totals().1,
        "an unpriced child leaves a floor"
    );
    assert!(delegated["by_model"]["gpt-6.1-sol"]["cost_usd"].is_null());
    assert!(delegated["by_model"]["gpt-6-luna"]["cost_usd"].is_number());

    // A child iteration that reports no ledger is unmeasured spend, never exact.
    let mut unmeasured = TurnAccumulator::default();
    unmeasured.apply(
        agent_event(json!({
            "sessionId": "sub_agent_session_vote-3",
            "kind": "iteration_end",
            "iterationInfo": {"model": "gpt-6.1-sol"},
        })),
        None,
    );
    assert!(unmeasured.delegated_usage.cost_totals().1);
    assert!(unmeasured.delegated_usage.to_value()["cost_usd"].is_null());
}

#[test]
fn budget_exhausted_is_surfaced_for_the_top_level_agent() {
    let mut acc = TurnAccumulator::default();
    let step = acc.apply(
        agent_event(json!({
            "sessionId": "sess",
            "kind": "budget_exhausted",
            "budgetKind": "llm_cost_usd",
            "costUsd": 1.25,
        })),
        None,
    );
    assert_eq!(
        step,
        Reduction::BudgetExhausted(Box::new(BudgetExhaustedInfo {
            kind: Some("llm_cost_usd".to_string()),
            cost_usd: Some(1.25),
            ..Default::default()
        }))
    );
}

#[test]
fn tool_ledger_counts_dual_id_spellings_once_and_coalesces_duplicate_starts() {
    // burin#2244: the announcement spelling `tool-call_x` and the executed
    // spelling `call_x` are the SAME call; count once and keep one start.
    let mut acc = TurnAccumulator::default();
    acc.apply(tool_call("tool-call_a1b2", "edit"), None);
    acc.apply(tool_call("call_a1b2", "edit"), None);
    acc.apply(tool_update("call_a1b2", None, "completed"), None);
    acc.apply(tool_call("call_ffee", "look"), None);

    assert_eq!(acc.tool_calls, vec!["edit".to_string(), "look".to_string()]);
    let raw_ids: Vec<&str> = acc
        .tool_call_events
        .iter()
        .map(|e| e.tool_call_id.as_str())
        .collect();
    assert_eq!(raw_ids, vec!["tool-call_a1b2", "call_a1b2", "call_ffee"]);
    let events: Vec<&str> = acc
        .tool_call_events
        .iter()
        .map(|e| e.event.as_str())
        .collect();
    assert_eq!(events, vec!["tool_call", "tool_call_update", "tool_call"]);
}

#[test]
fn provisional_tool_call_placeholder_is_promoted_only_after_concrete_name() {
    let mut acc = TurnAccumulator::default();
    acc.apply(tool_call_with_input("call_x", "tool_call", json!({})), None);
    acc.apply(
        tool_update("call_x", Some("tool_call"), "in_progress"),
        None,
    );
    assert!(
        acc.tool_call_events.is_empty(),
        "placeholder candidate frames are not user-facing tool evidence"
    );

    acc.apply(
        tool_update_with_io(
            "call_x",
            Some("look"),
            "pending",
            Some(json!({"query": "status.go"})),
            None,
        ),
        None,
    );
    acc.apply(
        tool_update_with_io(
            "call_x",
            Some("look"),
            "completed",
            None,
            Some(json!({"text": "ok"})),
        ),
        None,
    );

    assert_eq!(acc.tool_calls, vec!["look".to_string()]);
    let events: Vec<(&str, &str, &str)> = acc
        .tool_call_events
        .iter()
        .map(|e| (e.event.as_str(), e.tool_name.as_str(), e.status.as_str()))
        .collect();
    assert_eq!(
        events,
        vec![
            ("tool_call", "look", "pending"),
            ("tool_call_update", "look", "completed")
        ]
    );
}

#[test]
fn a_call_harn_never_dispatched_leaves_no_evidence_beside_its_applied_retry() {
    let deferred = json!({
        "message": "This call was NOT executed.",
        "dispatch_receipt": {
            "schema": "harn.agent_tool_batch_disposition.v1",
            "disposition": "deferred",
        },
    });
    let mut acc = TurnAccumulator::default();
    acc.apply(tool_call("call_read", "read"), None);
    acc.apply(tool_call("call_edit", "edit"), None);
    acc.apply(tool_update("call_read", Some("read"), "completed"), None);
    acc.apply(
        tool_update_with_io("call_edit", Some("edit"), "failed", None, Some(deferred)),
        None,
    );
    acc.apply(tool_call("call_edit_2", "edit"), None);
    acc.apply(tool_update("call_edit_2", Some("edit"), "completed"), None);

    assert_eq!(acc.tool_calls, vec!["read", "edit"]);
    assert!(acc
        .tool_call_events
        .iter()
        .all(|event| event.tool_call_id != "call_edit"));
    let evidence = StopEvidence::from_tool_call_events(&acc.tool_call_events);
    assert_eq!(
        evidence.failed, 0,
        "a call that never ran is not a failed call"
    );
}

#[test]
fn finish_open_tool_call_events_adds_terminal_update_once() {
    let mut acc = TurnAccumulator::default();
    acc.apply(
        tool_call_with_input("call_open", "run", json!({"cmd": "go test"})),
        None,
    );
    acc.finish_open_tool_call_events("turn ended without terminal update");
    acc.finish_open_tool_call_events("turn ended without terminal update");

    assert_eq!(acc.tool_call_events.len(), 2);
    assert_eq!(acc.tool_call_events[0].event, "tool_call");
    assert_eq!(acc.tool_call_events[1].event, "tool_call_update");
    assert_eq!(acc.tool_call_events[1].status, "failed");
    assert_eq!(
        acc.tool_call_events[1].raw_output,
        Some(json!({"text": "turn ended without terminal update"}))
    );
}

#[test]
fn finish_open_tool_call_events_leaves_completed_calls_unchanged() {
    let mut acc = TurnAccumulator::default();
    acc.apply(tool_call("call_done", "run"), None);
    acc.apply(tool_update("call_done", Some("run"), "completed"), None);
    acc.finish_open_tool_call_events("turn ended without terminal update");

    assert_eq!(acc.tool_call_events.len(), 2);
    assert_eq!(acc.tool_call_events[1].status, "completed");
}

#[test]
fn tool_update_resolves_name_from_prior_announcement_by_dedup_key() {
    // A `tool_call_update` with no title still resolves its name from the
    // announcement recorded under the stripped dedup key.
    let mut acc = TurnAccumulator::default();
    acc.apply(tool_call("tool-call_z", "run"), None);
    acc.apply(tool_update("call_z", None, "completed"), None);
    assert_eq!(acc.tool_calls, vec!["run".to_string()]);
    assert_eq!(acc.tool_call_events.last().unwrap().tool_name, "run");
}

#[test]
fn nameless_first_sighting_is_dropped() {
    // An update we have never seen a name for cannot be attributed.
    let mut acc = TurnAccumulator::default();
    assert_eq!(
        acc.apply(tool_update("call_new", None, "completed"), None),
        Reduction::Absorbed
    );
    assert!(acc.tool_calls.is_empty());
    assert!(acc.tool_call_events.is_empty());
}

#[test]
fn ttft_records_once_on_first_output_and_never_moves() {
    let mut acc = TurnAccumulator::default();
    // A leading empty/whitespace chunk is not output, so it must not set TTFT.
    acc.apply(text("   "), Some(5));
    assert_eq!(acc.ttft_ms, None);
    acc.apply(text("hello"), Some(42));
    assert_eq!(acc.ttft_ms, Some(42));
    // A later tool call does not overwrite the first reading.
    acc.apply(tool_call("call_1", "look"), Some(100));
    assert_eq!(acc.ttft_ms, Some(42));
}

#[test]
fn tool_call_can_be_first_output_for_ttft() {
    let mut acc = TurnAccumulator::default();
    acc.apply(tool_call("call_1", "look"), Some(17));
    assert_eq!(
        acc.ttft_ms,
        Some(17),
        "tool-first turns record TTFT on the tool call"
    );
}

#[test]
fn assistant_messages_group_per_iteration_and_flush() {
    let mut acc = TurnAccumulator::default();
    acc.apply(text("alpha"), None);
    acc.apply(text("beta"), None);
    acc.apply(tool_call("call_1", "look"), None);
    acc.apply(iteration_end(1, 0.01, 1, 1, 0, 0), None); // flush group 1
    acc.apply(text("gamma"), None);
    acc.apply(tool_call("call_2", "edit"), None);
    acc.flush_assistant_message(); // caller's settle flush
    assert_eq!(
        acc.assistant_messages,
        vec!["alphabeta".to_string(), "gamma".to_string()]
    );
    assert_eq!(acc.assistant_text, "alphabetagamma");
    assert_eq!(acc.tool_call_events[0].assistant_message_index, 0);
    assert_eq!(acc.tool_call_events[1].assistant_message_index, 1);
}

#[test]
fn escalation_receipt_last_write_wins() {
    let mut acc = TurnAccumulator::default();
    acc.apply(
        agent_event(json!({
            "sessionId": "sess",
            "kind": "typed_checkpoint",
            "checkpoint": { "schema": "burin.escalation_receipt.v1", "seq": 1 },
        })),
        None,
    );
    acc.apply(
        agent_event(json!({
            "sessionId": "sess",
            "kind": "typed_checkpoint",
            "checkpoint": { "schema": "burin.escalation_receipt.v1", "seq": 2 },
        })),
        None,
    );
    let receipt = acc.escalation_receipt.expect("captured");
    assert_eq!(receipt["seq"], json!(2), "last write wins");
}

#[test]
fn prompt_metadata_supplies_the_missing_terminal_without_overwriting_a_checkpoint() {
    let terminal = json!({"kind": "user_cancelled", "reason": "session/cancel", "owner": "user"});
    let result = json!({"stopReason": "cancelled", "_meta": {"harn": {"terminal": terminal}}});
    let mut acc = TurnAccumulator {
        assistant_text: "A partial answer".into(),
        ..Default::default()
    };
    assert_eq!(
        acc.adopt_prompt_result(&result),
        Some(burin_tui_protocol::HarnAgentTerminalKind::UserCancelled)
    );
    assert_eq!(acc.terminal_outcome, Some(terminal));
    assert!(acc.terminal_sealed_after_response);

    let checkpoint = json!({"kind": "policy_stop", "reason": "chosen", "owner": "policy"});
    acc.terminal_outcome = Some(checkpoint.clone());
    acc.terminal_sealed_after_response = false;
    assert_eq!(
        acc.adopt_prompt_result(&result),
        Some(burin_tui_protocol::HarnAgentTerminalKind::PolicyStop)
    );
    assert_eq!(acc.terminal_outcome, Some(checkpoint));
    assert!(!acc.terminal_sealed_after_response);
}

#[test]
fn prompt_terminal_ordering_keeps_faults_incidental_only_after_a_real_reply() {
    for kind in ["provider_error", "runtime_error", "policy_budget"] {
        for has_reply in [false, true] {
            let mut acc = TurnAccumulator {
                assistant_text: if has_reply {
                    "Delivered reply".into()
                } else {
                    String::new()
                },
                ..Default::default()
            };
            acc.adopt_prompt_result(&json!({"_meta": {"harn": {"terminal": {
                "kind": kind, "owner": "harness", "reason": "late-terminal"
            }}}}));
            assert_eq!(
                acc.prompt_terminal_receipt().decides_turn(),
                !has_reply,
                "{kind}"
            );
            // An earlier checkpoint stays authoritative even after text arrives.
            acc.terminal_sealed_after_response = false;
            acc.assistant_text = "Delivered reply".into();
            assert!(acc.prompt_terminal_receipt().decides_turn(), "{kind}");
        }
    }
}

#[test]
fn runtime_reply_observation_is_nonempty_and_preserves_earlier_terminal_authority() {
    let mut acc = TurnAccumulator::default();
    for value in [
        Value::Null,
        json!(""),
        json!("  "),
        json!({"text":"not a normalized reply"}),
    ] {
        acc.observe_runtime_reply(Some(&value));
        assert!(!acc.has_final_response());
    }
    acc.observe_runtime_reply(Some(&json!("Captured final reply")));
    assert!(acc.has_final_response());
    assert!(
        acc.assistant_text.is_empty(),
        "capture must not rewrite streamed text"
    );
    acc.adopt_prompt_result(&json!({"_meta":{"harn":{"terminal":{
        "kind":"provider_error","owner":"provider","reason":"late-fault"
    }}}}));
    assert!(!acc.prompt_terminal_receipt().decides_turn());
    acc.terminal_sealed_after_response = false;
    assert!(acc.prompt_terminal_receipt().decides_turn());
}

#[test]
fn absent_or_malformed_prompt_metadata_cannot_manufacture_a_terminal() {
    for terminal in [
        Value::Null,
        json!({}),
        json!({"kind": "user_cancelled"}),
        json!({"kind": 7, "owner": "user", "reason": "session/cancel"}),
        json!({"kind": "user_cancelled", "owner": "", "reason": "session/cancel"}),
        json!({"kind": "user_cancelled", "owner": "user", "reason": null}),
    ] {
        let mut acc = TurnAccumulator::default();
        assert_eq!(
            acc.adopt_prompt_result(&json!({"_meta": {"harn": {"terminal": terminal}}})),
            None
        );
        assert_eq!(acc.terminal_outcome, None);
    }
    let mut acc = TurnAccumulator::default();
    assert_eq!(
        acc.adopt_prompt_result(&json!({"stopReason": "end_turn"})),
        None
    );
}

#[test]
fn future_terminal_vocabulary_is_preserved_without_becoming_user_cancelled() {
    let terminal =
        json!({"kind": "future_kind", "owner": "future_owner", "reason": "future_reason"});
    let mut acc = TurnAccumulator::default();
    assert_eq!(
        acc.adopt_prompt_result(&json!({"_meta": {"harn": {"terminal": terminal}}})),
        Some(burin_tui_protocol::HarnAgentTerminalKind::Unrecognized(
            "future_kind".into()
        ))
    );
    assert_eq!(acc.terminal_outcome, Some(terminal));
}

#[test]
fn terminal_outcome_is_captured_from_harn_checkpoint() {
    let terminal = json!({
        "kind": "policy_stop",
        "reason": "post_turn_stop",
        "owner": "policy",
    });
    let mut acc = TurnAccumulator::default();
    acc.apply(
        agent_event(json!({
            "sessionId": "sess",
            "kind": "typed_checkpoint",
            "checkpoint": {
                "schema": "harn.agent_terminal.v1",
                "terminal": terminal,
            },
        })),
        None,
    );
    assert_eq!(acc.terminal_outcome, Some(terminal));
}

#[test]
fn delegated_permission_activity_is_surfaced_for_persistence() {
    let mut acc = TurnAccumulator::default();
    let reduction = acc.apply(
        agent_event(json!({
            "sessionId": "sub_agent_session_worker-1",
            "kind": "typed_checkpoint",
            "checkpoint": {
                "schema": "harn.tool_permission_activity.v1",
                "kind": "tool_permission",
                "id": "permission-1",
                "request_id": "request-1",
                "tool_name": "write_file",
                "scope": {
                    "tool_kind": "edit",
                    "side_effect": "workspace_write",
                    "capabilities": ["fs.write"]
                },
                "outcome": "approved",
                "decider": "person",
                "policy_evaluations": [],
                "requester": {"session_id": "sub_agent_session_worker-1"},
                "occurred_at_ms": 42
            }
        })),
        None,
    );
    let Reduction::ToolPermissionActivity { activity } = reduction else {
        panic!("delegated permission decision must not be filtered as child usage")
    };
    assert_eq!(activity.request_id, "request-1");
}

#[test]
fn stance_transition_is_captured() {
    let mut acc = TurnAccumulator::default();
    acc.apply(
        RenderEvent::StanceTransition {
            session_id: "sess".into(),
            phase: "armed".into(),
            escape_tool: "request_write_access".into(),
            allowed_tools: vec!["look".into()],
            justification: None,
            consent: None,
            reason: Some("read-only".into()),
        },
        None,
    );
    assert_eq!(acc.stance_transitions.len(), 1);
    assert_eq!(acc.stance_transitions[0].phase, "armed");
}

#[test]
fn skill_activation_loads_state() {
    let mut acc = TurnAccumulator::default();
    acc.apply(
        RenderEvent::SkillActivated {
            session_id: "sess".into(),
            name: "grounding".into(),
            iteration: 2,
            reason: Some("relevant".into()),
        },
        None,
    );
    acc.apply(
        RenderEvent::SkillScopeTools {
            session_id: "sess".into(),
            name: "grounding".into(),
            allowed_tools: vec!["look".into(), "edit".into()],
        },
        None,
    );
    assert_eq!(acc.skill_states.len(), 1);
    assert_eq!(acc.skill_states[0].name, "grounding");
    assert!(acc.skill_states[0].loaded);
    assert_eq!(
        acc.skill_states[0].allowed_tools,
        vec!["look".to_string(), "edit".to_string()]
    );
}

#[test]
fn caller_routed_frames_are_left_untouched() {
    let mut acc = TurnAccumulator::default();
    for event in [
        RenderEvent::Response {
            id: json!(1),
            result: json!({}),
        },
        RenderEvent::Error {
            id: json!(1),
            code: 1,
            message: "boom".into(),
            data: None,
        },
        RenderEvent::EngineExited { reason: None },
        RenderEvent::HostRequest {
            id: json!(1),
            method: "host/call".into(),
            params: json!({}),
        },
    ] {
        assert_eq!(acc.apply(event, None), Reduction::Absorbed);
    }
    assert!(acc.tool_calls.is_empty());
    assert_eq!(acc.llm_call_count, 0);
}

fn call_progress(content: Value) -> String {
    serde_json::json!({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": "sess",
            "update": { "sessionUpdate": "call_progress", "content": content },
        },
    })
    .to_string()
}

/// Harn v0.10.148's shape (#9798): each `call_progress` names its call and carries
/// the call's whole `visible_text`; when the done sentinel is stripped, the delta
/// restates the cleaned text, and `agent_message_chunk` sends it once more.
/// Appending every delta and the chunk recorded "Six bytes." three times.
#[test]
fn a_streamed_reply_is_recorded_once_per_call() {
    let mut acc = TurnAccumulator::default();
    for content in [
        serde_json::json!({"toolCallId": "call-1", "visible_delta": "Six ", "visible_text": "Six "}),
        serde_json::json!({"toolCallId": "call-1", "visible_delta": "bytes. ##DONE", "visible_text": "Six bytes. ##DONE"}),
        serde_json::json!({"toolCallId": "call-1", "delta": "##", "visible_delta": "Six bytes.", "visible_text": "Six bytes."}),
    ] {
        acc.apply_frame(&call_progress(content), None);
    }
    acc.apply(text("Six bytes."), None);
    acc.flush_assistant_message();
    assert_eq!(acc.assistant_messages, vec!["Six bytes.".to_string()]);
    assert_eq!(acc.assistant_text, "Six bytes.");
}

/// Controls: a path with no `call_progress` still appends its chunks, and a
/// producer that sends only deltas still appends them.
#[test]
fn chunk_only_and_delta_only_paths_still_append() {
    let mut chunks = TurnAccumulator::default();
    chunks.apply(text("Hel"), None);
    chunks.apply(text("lo."), None);
    chunks.flush_assistant_message();
    chunks.apply(text("Next call."), None);
    chunks.flush_assistant_message();
    assert_eq!(
        chunks.assistant_messages,
        vec!["Hello.".to_string(), "Next call.".to_string()]
    );
    assert_eq!(chunks.assistant_text, "Hello.Next call.");

    let mut deltas = TurnAccumulator::default();
    for delta in ["Two ", "parts."] {
        deltas.apply_frame(
            &call_progress(serde_json::json!({"visible_delta": delta})),
            None,
        );
    }
    deltas.flush_assistant_message();
    assert_eq!(deltas.assistant_messages, vec!["Two parts.".to_string()]);
}

/// A chunk that only appears inside an earlier call's text is new text: the
/// next call's reply starting with "run" is kept after "I will run it".
#[test]
fn a_chunk_matching_an_earlier_call_only_by_substring_is_kept() {
    let mut acc = TurnAccumulator::default();
    acc.apply_frame(
        &call_progress(
            serde_json::json!({"toolCallId": "call-1", "visible_text": "I will run it."}),
        ),
        None,
    );
    acc.apply(text("run"), None);
    acc.apply(text(" finished cleanly."), None);
    acc.flush_assistant_message();
    assert_eq!(
        acc.assistant_messages,
        vec!["I will run it.run finished cleanly.".to_string()]
    );
}
