//! Byte-identical turn goldens for `agent_turn_to_value`.

use super::*;
use serde_json::json;

use tokio::sync::mpsc;

use super::test_frames::*;

fn golden_dir() -> std::path::PathBuf {
    std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/turn-accumulator-golden")
}

#[tokio::test]
async fn preparation_progress_reaches_the_partial_result_without_fabricating_a_clock() {
    let frame = json!({
        "jsonrpc": "2.0", "method": "session/update", "params": {
            "sessionId": "preparing", "update": {"sessionUpdate": "progress", "_meta": {"harn": {
                "phase": "module_preparation", "message": "Preparing modules",
                "data": {"schema": "harn.module_preparation.v1", "state": "advancing", "modules_compiled": 78}
            }}}
        }
    });
    let local_guard = json!({
        "jsonrpc": "2.0", "method": "_harn/agentEvent",
        "params": {"sessionId": "preparing", "kind": "iteration_start"}
    });
    let drained = drain_frames(vec![frame.to_string(), local_guard.to_string()], 1).await;
    let mut turn = turn_from_drained(drained, "preparing", vec![]);
    turn.startup_timing = Some(json!({"process_start_observed": true}));
    let result = agent_turn_to_value(&turn, "reply");
    assert_eq!(result["completed"], false);
    assert_eq!(result["usage"]["llm_call_attempts"], 0);
    assert_eq!(turn.iteration_attempts, 1);
    assert_eq!(turn.observed_provider_requests(), None);
    assert_eq!(
        result["startup_phase_receipt"]["first_model_attempt"]["attempt_count_lower_bound"],
        Value::Null
    );
    assert_eq!(result["phase_progress"]["clock"], "session_prompt");
    assert_eq!(result["phase_progress"]["dropped"], 0);
    let event = &result["phase_progress"]["events"][0];
    assert!(event["prompt_elapsed_ms"].is_null());
    assert_eq!(event["session_id"], "preparing");
    assert_eq!(event["progress"]["data"]["modules_compiled"], 78);
    assert_eq!(
        result["startup_phase_receipt"]["pending_phase"]["name"],
        "module_preparation"
    );
    assert_eq!(
        result["startup_phase_receipt"]["first_model_attempt"]["reached"],
        Value::Null
    );
    turn.phase_progress.push(json!({"progress": {
        "phase": "module_preparation", "data": {"state": "completed"}
    }}));
    assert!(
        agent_turn_to_value(&turn, "reply")["startup_phase_receipt"]["pending_phase"]["name"]
            .is_null()
    );
}

#[tokio::test]
async fn completed_preparation_is_not_pending_after_progress_overflow() {
    let progress = |state| {
        json!({"jsonrpc": "2.0", "method": "session/update", "params": {
            "sessionId": "preparing", "update": {"sessionUpdate": "progress", "_meta": {"harn": {
                "phase": "module_preparation", "message": "Preparing modules",
                "data": {"schema": "harn.module_preparation.v1", "state": state}
            }}}
        }})
        .to_string()
    };
    let mut frames = vec![progress("advancing"); 300];
    frames.push(progress("completed"));
    let drained = drain_frames(frames, 1).await;
    let mut turn = turn_from_drained(drained, "preparing", vec![]);
    turn.startup_timing = Some(json!({"process_start_observed": true}));
    let result = agent_turn_to_value(&turn, "reply");
    assert_eq!(result["usage"]["llm_call_attempts"], 0);
    assert_eq!(result["phase_progress"]["dropped"], 45);
    assert_eq!(
        result["startup_phase_receipt"]["latest_preparation_observation"]["progress"]["data"]
            ["state"],
        "completed"
    );
    assert!(result["startup_phase_receipt"]["pending_phase"]["name"].is_null());
    assert_eq!(
        result["startup_phase_receipt"]["pending_phase"]["observed"],
        false
    );
}

fn assert_golden(name: &str, value: &Value) {
    let path = golden_dir().join(format!("{name}.json"));
    let rendered = format!(
        "{}\n",
        serde_json::to_string_pretty(value).expect("serialize golden value")
    );
    if std::env::var_os("BURIN_UPDATE_GOLDEN").is_some() {
        std::fs::create_dir_all(golden_dir()).expect("create golden dir");
        std::fs::write(&path, rendered).expect("write golden");
        return;
    }
    let expected = std::fs::read_to_string(&path).unwrap_or_else(|error| {
        panic!("missing golden `{name}` ({error}); run with BURIN_UPDATE_GOLDEN=1")
    });
    assert_eq!(
        rendered, expected,
        "byte-identical golden drift for `{name}` (agent_turn_to_value changed)"
    );
}

#[test]
fn dispatched_but_silent_model_is_an_attempt_without_a_first_token() {
    let mut turn = turn_from_drained(DrainedPromptTurn::default(), "dispatched", vec![]);
    turn.startup_timing = Some(json!({"process_start_observed": true}));
    let before = agent_turn_to_value(&turn, "reply");
    assert_eq!(
        before["startup_phase_receipt"]["first_model_attempt"]["reached"],
        Value::Null
    );
    assert_eq!(before["usage"]["llm_call_attempts"], 0);
    turn.first_provider_dispatch = Some(json!({
        "prompt_elapsed_ms": 12, "session_id": "dispatched", "call": {"callId": "physical-1"}
    }));
    let after = agent_turn_to_value(&turn, "reply");
    assert_eq!(after["usage"]["llm_call_attempts"], 1);
    assert_eq!(
        after["startup_phase_receipt"]["first_model_attempt"]["reached"],
        true
    );
    assert_eq!(
        after["startup_phase_receipt"]["first_model_attempt"]["dispatch_observation"]["call"]
            ["callId"],
        "physical-1"
    );
    assert!(turn.ttft_ms.is_none());
    assert_eq!(turn.llm_call_count, 0);
    assert!(after["startup_phase_receipt"]["pending_phase"].is_null());
    turn.first_provider_dispatch = None;
    turn.llm_call_count = 2;
    turn.iteration_attempts = 3;
    let guarded = agent_turn_to_value(&turn, "reply");
    assert_eq!(guarded["usage"]["llm_calls"], 2);
    assert_eq!(
        guarded["startup_phase_receipt"]["first_model_attempt"]["reached"],
        Value::Null
    );
}

/// Drain a fully-buffered synthetic frame stream to a settled turn. All
/// frames are queued and the sender dropped before the drain runs, so the
/// terminal `prompt_response` breaks the loop deterministically with no
/// timeout and no time advance.
async fn drain_frames(frames: Vec<String>, prompt_id: u64) -> DrainedPromptTurn {
    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    for frame in frames {
        tx.send(frame).expect("queue frame");
    }
    drop(tx);
    drain_prompt_turn_uncontrolled(
        &mut rx,
        prompt_id,
        Duration::from_secs(180),
        None,
        None,
        |_id, _method, _params| Ok(()),
    )
    .await
    .expect("drain")
}

/// Map a drained turn onto an [`AgentTurn`] exactly as [`run_agent_turn`]
/// does, minus the runtime-variable `wall_clock_ms`/`runtime_result` (fixed
/// to `0`/`None` for determinism). This makes the golden equal to what a
/// real headless run would serialize for the same frame stream.
fn turn_from_drained(
    drained: DrainedPromptTurn,
    session_id: &str,
    control_requests: Vec<String>,
) -> AgentTurn {
    finish_agent_turn(
        drained,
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
            control_requests,
            control_events: None,
            permission_verdicts: vec![],
            session_id: session_id.to_string(),
            session_projection: None,
            session_mode_id: None,
            wall_clock_ms: 0,
            prompt_started_at: None,
        },
    )
}

fn goal_checkpoint(outcome: Option<Value>) -> String {
    let mut checkpoint = json!({"schema":"harn.agent_terminal.v1", "terminal":{
        "kind":"natural", "owner":"agent", "reason":"end_turn"
    }});
    if let Some(outcome) = outcome {
        checkpoint["goal_outcome"] = outcome;
    }
    json!({"jsonrpc":"2.0", "method":"_harn/agentEvent", "params":{
        "sessionId":"goal", "kind":"typed_checkpoint", "checkpoint":checkpoint
    }})
    .to_string()
}

#[test]
fn goal_outcome_reaches_the_final_headless_envelope_from_both_prompt_paths() {
    for outcome in [
        Some(json!({"kind":"not_achieved", "evidence_id":"assessment"})),
        Some(json!({"kind":"unknown", "future_detail":{"retained":true}})),
        Some(Value::Null),
        None,
    ] {
        for fallback in [false, true] {
            let mut drained = DrainedPromptTurn::default();
            let mut pump = |_: Value, _: &str, _: &Value| -> Result<Option<Value>> { Ok(None) };
            let mut result = json!({"stopReason":"end_turn"});
            if fallback {
                result["_meta"] = json!({"harn":{"terminal":{
                    "kind":"natural", "owner":"agent", "reason":"end_turn"
                }}});
                if let Some(outcome) = &outcome {
                    result["_meta"]["harn"]["goal_outcome"] = outcome.clone();
                }
            } else {
                drained
                    .handle_frame(&goal_checkpoint(outcome.clone()), 41, None, &mut pump)
                    .unwrap();
            }
            let frame = json!({"jsonrpc":"2.0", "id":41, "result":result}).to_string();
            assert!(matches!(
                drained.handle_frame(&frame, 41, None, &mut pump).unwrap(),
                FrameStep::Completed
            ));
            let turn = turn_from_drained(drained, "goal", vec![]);
            assert_eq!(turn.goal_outcome, outcome);
            let envelope = agent_turn_to_value(&turn, "task");
            assert_eq!(envelope.get("goal_outcome").cloned(), outcome);
            assert_eq!(
                envelope["completed"], true,
                "transport must not add completion policy"
            );
        }
    }
}

#[test]
fn partial_prompt_error_retains_its_known_goal_assessment() {
    let outcome = json!({"kind":"not_achieved", "reason":"requirements_unmet"});
    let mut drained = DrainedPromptTurn::default();
    let mut pump = |_: Value, _: &str, _: &Value| -> Result<Option<Value>> { Ok(None) };
    drained
        .handle_frame(&goal_checkpoint(Some(outcome.clone())), 41, None, &mut pump)
        .unwrap();
    let frame = json!({"jsonrpc":"2.0", "id":41, "error":{
        "code":-32000, "message":"prompt failed"
    }})
    .to_string();
    let mut error = drained
        .handle_frame(&frame, 41, None, &mut pump)
        .err()
        .expect("prompt error")
        .downcast::<PromptResponseError>()
        .unwrap();
    let pending = *error.pending_drained.take().expect("owned partial prompt");
    let turn = turn_from_drained(pending, "goal", vec![]);
    assert!(turn.prompt_result.is_none());
    assert_eq!(turn.goal_outcome, Some(outcome.clone()));
    let envelope = agent_turn_to_value(&turn, "task");
    assert_eq!(envelope["goal_outcome"], outcome);
    assert_eq!(envelope["completed"], false);
}

#[tokio::test(flavor = "current_thread")]
async fn inference_speed_samples_reach_json_only_after_settling() {
    let mut frames = Vec::new();
    for (call_id, is_final, rate, replayed) in [
        ("historical-call", true, Some(999.0), true),
        ("completed-call", false, Some(68.6), false),
        ("completed-call", true, Some(51.0), false),
        ("failed-call", true, None, false),
    ] {
        frames.push(
            json!({
                "jsonrpc": "2.0", "method": "session/update",
                "params": {"sessionId": "speed-session", "update": {
                    "sessionUpdate": "inference_speed", "_meta": {"harn": {
                        "kind": "inference_speed", "callId": call_id,
                        "provider": "fixture-provider", "model": "fixture-model",
                        "phase": if is_final { "complete" } else { "responding" },
                        "isFinal": is_final, "elapsedMs": 6300,
                        "timeToFirstTokenMs": 1300, "outputTokens": 255,
                        "outputTokensPerSecond": rate, "tokenSource": "provider",
                        "replayed": replayed
                    }}
                }}
            })
            .to_string(),
        );
    }
    frames.push(prompt_response_frame(7));
    let drained = drain_frames(frames, 7).await;
    assert!(
        drained.completed,
        "the real prompt terminal must be reached"
    );
    let turn = turn_from_drained(drained, "speed-session", vec![]);
    let value = agent_turn_to_value(&turn, "speed task");
    assert_eq!(
        value["usage"]["inference_speed"],
        json!([
            {
                "call_id": "completed-call", "provider": "fixture-provider", "model": "fixture-model",
                "time_to_first_token_ms": 1300, "output_tokens": 255,
                "output_tokens_per_second": 51.0, "token_source": "provider"
            },
            {
                "call_id": "failed-call", "provider": "fixture-provider", "model": "fixture-model",
                "time_to_first_token_ms": 1300, "output_tokens": 255,
                "output_tokens_per_second": null, "token_source": "provider"
            }
        ])
    );
}

#[tokio::test(flavor = "current_thread")]
async fn host_request_trace_survives_the_frame_drain_and_final_envelope_without_values() {
    let mut frames = Vec::new();
    let mut expected_traces = Vec::new();
    for (id, function) in [
        (41, "scan_candidates"),
        (42, "scan_candidates"),
        (43, "scan_turn"),
    ] {
        let trace = json!({
            "caller": {"module": "launch_trace.harn", "function": function},
            "arguments": {
                "path": {"value_type": "string"},
                "command": {"value_type": "string"},
                "candidates": {"value_type": "list", "list_length": 2}
            }
        });
        frames.push(
            json!({
                "jsonrpc": "2.0", "id": id, "method": "host/call",
                "params": {
                    "name": "env.scan",
                    "params": {
                        "path": "/private/trace-sentinel-path",
                        "command": "trace-sentinel-command",
                        "candidates": ["trace-sentinel-member", "other"]
                    },
                    "_meta": {"harn": {"requestTrace": trace}}
                }
            })
            .to_string(),
        );
        expected_traces.push(trace);
    }
    frames.push(prompt_response_frame(7));
    let drained = drain_frames(frames, 7).await;
    assert!(drained.completed, "the terminal frame must be reached");
    let turn = turn_from_drained(drained, "trace-session", vec![]);
    let value = agent_turn_to_value(&turn, "trace task");
    let requests = value["host_requests"]
        .as_array()
        .expect("ordered host trace");
    assert_eq!(requests.len(), 3, "no requests may be dropped or merged");
    for (request, trace) in requests.iter().zip(&expected_traces) {
        assert_eq!(request["operation"], "host/call:env.scan");
        assert_eq!(&request["trace"], trace);
    }
    assert_eq!(
        requests[0], requests[1],
        "the repeated shape must remain visible"
    );
    assert_ne!(
        requests[1], requests[2],
        "the two callers must remain distinct"
    );
    let serialized = serde_json::to_string(requests).expect("serialize host trace");
    for sentinel in [
        "trace-sentinel-path",
        "trace-sentinel-command",
        "trace-sentinel-member",
    ] {
        assert!(
            !serialized.contains(sentinel),
            "argument value leaked: {sentinel}"
        );
    }
}

#[tokio::test(flavor = "current_thread")]
async fn malformed_host_trace_fails_without_quoting_payload_values_or_routing_it() {
    let frame = json!({
        "jsonrpc": "2.0", "id": 41, "method": "host/call",
        "params": {
            "name": "runtime.pipeline_input",
            "_meta": {"harn": {"requestTrace": {
                "caller": {"module": "trace.harn", "function": {"value": "trace-secret-sentinel"}},
                "arguments": {}
            }}}
        }
    })
    .to_string();
    let mut drained = DrainedPromptTurn::default();
    let mut routed = 0;
    let result = drained.handle_frame(&frame, 7, None, &mut |_id, _method, _params| {
        routed += 1;
        Ok(None)
    });
    let message = result
        .err()
        .expect("malformed trace must be rejected")
        .to_string();
    assert_eq!(message, "invalid Harn host-request trace");
    assert!(!message.contains("trace-secret-sentinel"));
    assert_eq!(routed, 0);
    assert!(drained.host_requests.is_empty());
}

#[tokio::test(flavor = "current_thread")]
async fn golden_plain_turn() {
    const SID: &str = "sess-golden-plain";
    let drained = drain_frames(
        vec![
            iteration_start_event_frame(SID, 0),
            assistant_chunk_frame(SID, "Hello "),
            assistant_chunk_frame(SID, "world."),
            iteration_end_event_frame(SID, 1, 0.012, 900, 120, 32, 8),
            prompt_response_frame(7),
        ],
        7,
    )
    .await;
    let turn = turn_from_drained(drained, SID, vec!["session/prompt".to_string()]);
    assert_golden("plain_turn", &agent_turn_to_value(&turn, "say hi"));
}

#[tokio::test(flavor = "current_thread")]
async fn golden_multi_tool_turn() {
    const SID: &str = "sess-golden-multitool";
    let drained = drain_frames(
        vec![
            tool_call_frame(SID, "call_1", "look"),
            tool_call_update_frame(SID, "call_1", None, "completed"),
            tool_call_frame_with_raw_input(
                SID,
                "call_2",
                "edit",
                Some(json!({ "path": "a.rs", "old_string": "1", "new_string": "2" })),
            ),
            tool_call_update_frame_with_raw_payloads(
                SID,
                "call_2",
                None,
                "completed",
                None,
                Some(json!({ "summary": "Edited a.rs" })),
            ),
            iteration_end_event_frame(SID, 1, 0.02, 1500, 240, 64, 16),
            assistant_chunk_frame(SID, "Done."),
            prompt_response_frame(9),
        ],
        9,
    )
    .await;
    let turn = turn_from_drained(drained, SID, vec!["session/prompt".to_string()]);
    let value = agent_turn_to_value(&turn, "edit a.rs");
    assert_eq!(
        value["tool_call_events"].as_array().map(Vec::len),
        Some(4),
        "diagnostic lifecycle evidence stays available"
    );
    assert_eq!(
        value["transcript"]["tool_calls"].as_array().map(Vec::len),
        Some(2),
        "the readable projection fires and emits one row per logical action"
    );
    assert_eq!(
        value["transcript"]["tool_calls"][1]["name"], "edit",
        "the readable projection uses the plain tool-name field"
    );
    assert_eq!(
        value["transcript"]["tool_calls"][1]["input"]["path"], "a.rs",
        "input is carried onto the logical call instead of split across frames"
    );
    assert_eq!(
        value["transcript"]["tool_calls"][1]["output"]["summary"], "Edited a.rs",
        "output is carried onto the same logical call"
    );
    assert_golden("multi_tool_turn", &value);
}

#[tokio::test(flavor = "current_thread")]
async fn golden_dual_id_tool_turn() {
    // burin#2244 (§B): the announcement spelling `tool-call_a1b2` and the
    // executed spelling `call_a1b2` are the SAME call — counted once on
    // `tool_calls`, with duplicate starts coalesced in `tool_call_events`.
    const SID: &str = "sess-golden-dualid";
    let drained = drain_frames(
        vec![
            tool_call_frame(SID, "tool-call_a1b2", "edit"),
            tool_call_frame(SID, "call_a1b2", "edit"),
            tool_call_update_frame(SID, "call_a1b2", None, "completed"),
            tool_call_frame(SID, "call_ffee", "look"),
            prompt_response_frame(11),
        ],
        11,
    )
    .await;
    let turn = turn_from_drained(drained, SID, vec!["session/prompt".to_string()]);
    assert_golden("dual_id_tool_turn", &agent_turn_to_value(&turn, "refactor"));
}

#[tokio::test(flavor = "current_thread")]
async fn golden_tool_error_turn() {
    const SID: &str = "sess-golden-toolerr";
    let drained = drain_frames(
        vec![
            tool_call_frame(SID, "call_1", "run"),
            tool_call_update_frame(SID, "call_1", None, "failed"),
            iteration_end_event_frame(SID, 1, 0.008, 700, 40, 0, 0),
            prompt_response_frame(13),
        ],
        13,
    )
    .await;
    let turn = turn_from_drained(drained, SID, vec!["session/prompt".to_string()]);
    assert_golden("tool_error_turn", &agent_turn_to_value(&turn, "run tests"));
}

#[tokio::test(flavor = "current_thread")]
async fn golden_stance_skill_turn() {
    const SID: &str = "sess-golden-stanceskill";
    let drained = drain_frames(
        vec![
            stance_transition_frame(SID, "armed", "request_write_access", &["look"], "read-only"),
            skill_activated_frame(SID, "grounding", 1, "relevant"),
            skill_scope_tools_frame(SID, "grounding", &["look", "edit"]),
            assistant_chunk_frame(SID, "Read-only pass complete."),
            prompt_response_frame(15),
        ],
        15,
    )
    .await;
    let turn = turn_from_drained(drained, SID, vec!["session/prompt".to_string()]);
    assert_golden("stance_skill_turn", &agent_turn_to_value(&turn, "inspect"));
}

#[tokio::test(flavor = "current_thread")]
async fn golden_usage_iteration_turn() {
    const SID: &str = "sess-golden-usage";
    let mut frames = Vec::new();
    for iteration in 0..3u64 {
        let calls = iteration + 1;
        frames.push(iteration_start_event_frame(SID, iteration));
        frames.push(iteration_end_event_frame(
            SID,
            calls,
            0.01 * calls as f64,
            500 * calls,
            60 * calls,
            16 * calls,
            4 * calls,
        ));
    }
    frames.push(assistant_chunk_frame(SID, "Converged."));
    frames.push(prompt_response_frame(17));
    let drained = drain_frames(frames, 17).await;
    let turn = turn_from_drained(drained, SID, vec!["session/prompt".to_string()]);
    assert_golden(
        "usage_iteration_turn",
        &agent_turn_to_value(&turn, "iterate"),
    );
}

#[test]
fn golden_usage_rollup_presenter() {
    // Presenter coverage for the driver-measured timing fields (wall/TTFT),
    // which the reduction-driven cases hold at 0/None for determinism.
    let turn = AgentTurn {
        completed: true,
        assistant_text: "done".to_string(),
        assistant_messages: vec!["done".to_string()],
        session_id: "sess-golden-rollup".to_string(),
        control_requests: vec!["session/prompt".to_string()],
        usage_totals: UsageTotals {
            input_tokens: 1200,
            output_tokens: 300,
            cache_read_tokens: 64,
            cache_write_tokens: 16,
            cost_usd: 0.0421,
            ..Default::default()
        },
        llm_call_count: 4,
        iteration_attempts: 4,
        wall_clock_ms: 7321,
        ttft_ms: Some(512),
        ..Default::default()
    };
    assert_golden(
        "usage_rollup_presenter",
        &agent_turn_to_value(&turn, "task"),
    );
}

#[test]
fn golden_escalation_receipt_presenter() {
    let turn = AgentTurn {
        completed: true,
        assistant_text: "repaired".to_string(),
        assistant_messages: vec!["repaired".to_string()],
        session_id: "sess-golden-escalation".to_string(),
        control_requests: vec!["session/prompt".to_string()],
        escalation_receipt: Some(json!({
            "schema": "burin.escalation_receipt.v1",
            "from_model": { "provider": "local", "model": "gemma" },
            "to_model": { "provider": "anthropic", "model": "claude-opus-4-8" },
            "turns_before_escalation": 5,
            "cost": { "actual_cost_usd": 0.04, "dollars_saved_usd": 0.67 },
        })),
        ..Default::default()
    };
    assert_golden(
        "escalation_receipt_presenter",
        &agent_turn_to_value(&turn, "fix the failing test"),
    );
}

#[test]
fn golden_budget_exhausted_presenter() {
    let turn = AgentTurn {
        completed: true,
        assistant_text: String::new(),
        session_id: "sess-golden-budget".to_string(),
        control_requests: vec!["session/prompt".to_string()],
        incomplete_reason: Some("inactivity_timeout_with_terminal_status".to_string()),
        budget_exhausted: Some(BudgetExhaustedStatus {
            kind: Some("llm_cost_usd".to_string()),
            cost_usd: Some(1.2500),
            ..Default::default()
        }),
        usage_totals: UsageTotals {
            input_tokens: 8000,
            output_tokens: 900,
            cache_read_tokens: 128,
            cache_write_tokens: 32,
            cost_usd: 1.25,
            ..Default::default()
        },
        llm_call_count: 12,
        iteration_attempts: 12,
        ..Default::default()
    };
    assert_golden(
        "budget_exhausted_presenter",
        &agent_turn_to_value(&turn, "big task"),
    );
}

/// The envelope must report the tree THIS turn carried, not whatever the
/// process resolved first (bc#8755 review). Two turns in one test process,
/// each holding a different provenance, must project differently. Reading
/// from a process-global made the second turn report the first turn's tree.
#[tokio::test]
async fn the_envelope_reports_each_turns_own_pipeline_root() {
    use burin_tui_util::paths::{PipelineRootProvenance, PipelineRootSource};

    let provenance = |root: &str| PipelineRootProvenance {
        root: std::path::PathBuf::from(root),
        source: PipelineRootSource::SelectorEnv,
        ignored_selectors: Vec::new(),
        executed_pipeline: None,
    };

    let mut first = AgentTurn {
        session_id: "sess-root-a".to_string(),
        pipeline_root: Some(provenance("/trees/a/pipelines")),
        ..Default::default()
    };
    let second = AgentTurn {
        session_id: "sess-root-b".to_string(),
        pipeline_root: Some(provenance("/trees/b/pipelines")),
        ..Default::default()
    };

    let a = agent_turn_to_value(&first, "task");
    let b = agent_turn_to_value(&second, "task");
    assert_eq!(a["pipeline_root"]["root"], "/trees/a/pipelines");
    assert_eq!(b["pipeline_root"]["root"], "/trees/b/pipelines");
    assert_eq!(a["pipeline_root"]["source"], "selector_env");
    assert_eq!(
        a["pipeline_root"]["executed_pipeline"],
        Value::Null,
        "an entry point inside the reported tree adds no second path",
    );

    // A standalone entry file must be visible in the envelope, or a reader
    // sees only a root the run did not load (bc#8755 review finding
    // `cec762ff70bae670`).
    let standalone = AgentTurn {
        session_id: "sess-standalone".to_string(),
        pipeline_root: Some(PipelineRootProvenance {
            root: std::path::PathBuf::from("/trees/a/pipelines"),
            source: PipelineRootSource::StandalonePipelineFile,
            ignored_selectors: Vec::new(),
            executed_pipeline: Some(std::path::PathBuf::from("/tmp/custom.harn")),
        }),
        ..Default::default()
    };
    let projected = agent_turn_to_value(&standalone, "task");
    assert_eq!(
        projected["pipeline_root"]["executed_pipeline"],
        "/tmp/custom.harn"
    );
    assert_eq!(
        projected["pipeline_root"]["source"],
        "standalone_pipeline_file"
    );

    // A turn that never reached the pin reports null rather than borrowing
    // another turn's answer.
    first.pipeline_root = None;
    assert_eq!(
        agent_turn_to_value(&first, "task")["pipeline_root"],
        Value::Null
    );
}
