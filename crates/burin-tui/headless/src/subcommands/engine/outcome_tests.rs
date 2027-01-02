//! Unit tests for `outcome.rs`, split out at the 1500-line cap.

use super::*;

use crate::engine_driver::{agent_turn_to_value, BudgetExhaustedStatus, ToolCallEvent};
use burin_tui_protocol::ToolMutationStatus;
use burin_tui_util::workspace_authority::WorkspaceAuthority;
use serde_json::json;

#[path = "outcome_tests/test_summary.rs"]
mod test_summary;

fn host_requests(operations: &[&str]) -> Vec<crate::engine_driver::HostRequestRecord> {
    operations
        .iter()
        .map(|operation| crate::engine_driver::HostRequestRecord {
            operation: (*operation).to_owned(),
            trace: None,
            permission: None,
        })
        .collect()
}

#[test]
fn a_refused_session_close_does_not_reclassify_a_completed_non_studio_run() {
    let turn = AgentTurn {
        completed: true,
        assistant_text: "kept answer".to_string(),
        session_close: burin_tui_engine::SessionCloseOutcome::Failed {
            reason: "fixture close refused".to_string(),
        },
        ..Default::default()
    };
    let outcome = agent_turn_outcome(&turn);
    assert!(agent_turn_command_succeeds(&outcome));
    assert!(outcome.kind.is_none());
    let mut evidence = agent_turn_to_value(&turn, "reply");
    attach_agent_turn_outcome(&outcome, &mut evidence);
    assert_eq!(evidence["end_reason"], "completed");
    assert_eq!(evidence["assistant_text"], "kept answer");
    assert_eq!(evidence["session_close"]["status"], "failed");
    assert_eq!(evidence["session_close"]["reason"], "fixture close refused");
}

#[test]
fn failed_no_write_gate_vetoes_both_envelope_and_exit_without_a_declared_verifier() {
    for gate_passed in [false, true] {
        let turn = AgentTurn {
            completed: true,
            assistant_text: "I couldn't produce a reply. Please try again.".to_string(),
            completion_receipt: Some(serde_json::json!({
                "schema": "burin.completion_receipt.v1",
                "stop_decision": {"accepted": gate_passed},
                "gate_passed": gate_passed,
                "gate_reason": if gate_passed { "no_workspace_write" } else { "missing_visible_reply" },
                "product_session": {
                    "saw_write": false,
                    "any_verification_ran": false,
                    "declared_verify_command": ""
                }
            })),
            ..Default::default()
        };
        let outcome = agent_turn_outcome(&turn);
        assert_eq!(
            agent_turn_to_value(&turn, "reply ready")["completed"],
            gate_passed
        );
        assert_eq!(agent_turn_command_succeeds(&outcome), gate_passed);
        assert_eq!(
            outcome.kind,
            if gate_passed {
                None
            } else {
                Some("agent_incomplete")
            }
        );
        assert_eq!(outcome.terminal.completion, Completion::Unverified);
    }
}

#[test]
fn incomplete_turn_is_a_failure_not_silent_success() {
    // A turn cut off by the inactivity timeout must error (non-zero exit),
    // not return Ok and exit 0 — the bug this guards against.
    let turn = AgentTurn {
        completed: false,
        assistant_text: "partial".to_string(),
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    let outcome = agent_turn_outcome(&turn);
    let error = agent_turn_command_error(&outcome, value).expect("incomplete turn must fail");
    assert_eq!(error.exit_code, exit::ERROR);
}

/// The issue's measured stop: `repeated_non_retryable_denial` under
/// `tool_policy_rejected` on an untrusted workspace. The error names the
/// trust gate and `--trust-workspace`; with trust in place the same stop
/// points at the policy listing instead (#7868).
#[test]
fn a_policy_stop_on_an_untrusted_workspace_names_trust_and_the_flag() {
    let turn = AgentTurn {
        completed: false,
        incomplete_reason: Some(
            "agent_terminal_runtime_error [tool_policy_rejected]: repeated_non_retryable_denial"
                .to_string(),
        ),
        ..Default::default()
    };
    let untrusted = agent_turn_outcome_with_requirements(
        &turn,
        AgentTurnOutcomeRequirements {
            untrusted_workspace: true,
            ..Default::default()
        },
    );
    let error = untrusted.error.expect("a policy stop is a failure");
    assert!(error.contains("--trust-workspace"), "{error}");
    assert!(error.contains("not the permission policy"), "{error}");
    assert_eq!(untrusted.kind, Some("agent_incomplete"));

    let trusted = agent_turn_outcome(&turn);
    let error = trusted.error.expect("a policy stop is a failure");
    assert!(!error.contains("--trust-workspace"), "{error}");
    assert!(error.contains("permissions list"), "{error}");

    // Negative control: an unrelated stop on an untrusted workspace with no
    // denied call does not borrow the trust remedy.
    let timeout = AgentTurn {
        completed: false,
        incomplete_reason: Some("agent_terminal_wall_clock_timeout".to_string()),
        ..Default::default()
    };
    let outcome = agent_turn_outcome_with_requirements(
        &timeout,
        AgentTurnOutcomeRequirements {
            untrusted_workspace: true,
            ..Default::default()
        },
    );
    assert!(!outcome.error.expect("a timeout fails").contains("trust"));
}

/// The shape a live haiku run actually produced against the fix: the trust
/// gate denied every `edit`, and the loop then ended on
/// `completion_unverified`, not a policy stop. The denial evidence alone
/// must bring the trust remedy in, or the error again never names it.
#[test]
fn denied_edits_on_an_untrusted_workspace_name_trust_whatever_the_terminal_was() {
    let denied_edit = |id: &str| ToolCallEvent {
        tool_call_id: id.to_string(),
        tool_name: "edit".to_string(),
        status: "failed".to_string(),
        event: "tool_call_update".to_string(),
        assistant_message_index: 0,
        raw_input: None,
        raw_output: None,
        error_category: Some("permission_denied".to_string()),
        mutation_status: None,
    };
    let turn = AgentTurn {
        completed: false,
        incomplete_reason: Some("agent_terminal_completion_unverified".to_string()),
        tool_call_events: vec![denied_edit("e1"), denied_edit("e2")],
        ..Default::default()
    };
    let error = agent_turn_outcome_with_requirements(
        &turn,
        AgentTurnOutcomeRequirements {
            untrusted_workspace: true,
            workspace_authority: WorkspaceAuthority::Operator,
            ..Default::default()
        },
    )
    .error
    .expect("incomplete");
    assert!(error.contains("--trust-workspace"), "{error}");

    // Trusted workspace, same denials: the policy denied them, so trust is
    // not blamed.
    let error = agent_turn_outcome(&turn).error.expect("incomplete");
    assert!(!error.contains("--trust-workspace"), "{error}");
}

#[test]
fn data_only_denials_explain_the_deliberate_reading_limits_without_trust_advice() {
    let denied_command = ToolCallEvent {
        tool_call_id: "command-1".to_string(),
        tool_name: "run".to_string(),
        status: "failed".to_string(),
        event: "tool_call_update".to_string(),
        assistant_message_index: 0,
        raw_input: None,
        raw_output: None,
        error_category: Some("permission_denied".to_string()),
        mutation_status: None,
    };
    let mut tool_call_events = vec![denied_command];
    tool_call_events.extend((0..21).map(|index| ToolCallEvent {
        tool_call_id: format!("emit-{index}"),
        tool_name: "emit_review".to_string(),
        status: "completed".to_string(),
        event: "tool_call_update".to_string(),
        assistant_message_index: index + 1,
        raw_input: None,
        raw_output: None,
        error_category: None,
        mutation_status: None,
    }));
    let turn = AgentTurn {
        completed: false,
        incomplete_reason: Some("agent_terminal_policy_budget".to_string()),
        terminal_outcome: Some(serde_json::json!({
            "schema": "harn.agent_terminal.v1",
            "kind": "policy_budget",
            "reason": "policy_budget",
            "owner": "policy",
        })),
        tool_call_events,
        ..Default::default()
    };
    let error = agent_turn_outcome_with_requirements(
        &turn,
        AgentTurnOutcomeRequirements {
            workspace_authority: WorkspaceAuthority::DataOnly,
            // Data-only is a separate posture from the operator's trust grant.
            // Even if the shared trust resolver also says "denies mutations",
            // this explanation must name the actual data-only boundary.
            untrusted_workspace: true,
            ..Default::default()
        },
    )
    .error
    .expect("incomplete");

    assert!(error.contains("treated as data"), "{error}");
    assert!(error.contains("reading was allowed"), "{error}");
    assert!(
        error.contains("commands, network, desktop, and workspace edits were deliberately blocked"),
        "{error}"
    );
    assert!(!error.contains("--trust-workspace"), "{error}");
    assert!(!error.contains("untrusted"), "{error}");
    assert!(
        error.contains("machine reason: agent_terminal_policy_budget"),
        "{error}"
    );
}

#[test]
fn data_only_failures_without_denials_do_not_blame_the_workspace() {
    let turn = AgentTurn {
        completed: false,
        incomplete_reason: Some("agent_terminal_policy_budget".to_string()),
        terminal_outcome: Some(serde_json::json!({
            "schema": "harn.agent_terminal.v1",
            "kind": "policy_budget",
            "reason": "policy_budget",
            "owner": "policy",
        })),
        ..Default::default()
    };
    let error = agent_turn_outcome_with_requirements(
        &turn,
        AgentTurnOutcomeRequirements {
            workspace_authority: WorkspaceAuthority::DataOnly,
            untrusted_workspace: true,
            ..Default::default()
        },
    )
    .error
    .expect("incomplete");

    assert!(!error.contains("data-only"), "{error}");
    assert!(!error.contains("workspace was treated as data"), "{error}");
    assert!(!error.contains("--trust-workspace"), "{error}");
    assert!(!error.contains("untrusted"), "{error}");
    assert!(!error.contains("permissions list"), "{error}");
    assert!(!error.contains("permission policy"), "{error}");
    assert!(
        error.contains("machine reason: agent_terminal_policy_budget"),
        "{error}"
    );
}

#[test]
fn incomplete_envelope_does_not_deny_its_non_empty_answer() {
    let turn = AgentTurn {
        completed: false,
        assistant_text: "the requested answer".to_string(),
        incomplete_reason: Some("agent_terminal_policy_no_progress".to_string()),
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    let outcome = agent_turn_outcome(&turn);
    let error = agent_turn_command_error(&outcome, value).expect("incomplete turn must fail");
    let message = error.value["error"].as_str().expect("error message");
    assert!(
        message.contains("did produce an assistant response"),
        "{message}"
    );
    assert!(!message.contains("No answer was produced"), "{message}");
    assert_eq!(
        error.value["assistant_text"],
        serde_json::json!("the requested answer")
    );
}

#[test]
fn incomplete_envelope_still_reports_a_genuinely_absent_answer() {
    let turn = AgentTurn {
        completed: false,
        assistant_text: " \n".to_string(),
        incomplete_reason: Some("agent_terminal_policy_no_progress".to_string()),
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    let outcome = agent_turn_outcome(&turn);
    let error = agent_turn_command_error(&outcome, value).expect("incomplete turn must fail");
    let message = error.value["error"].as_str().expect("error message");
    assert!(
        message.contains("No answer was produced this turn"),
        "{message}"
    );
    assert!(
        !message.contains("did produce an assistant response"),
        "{message}"
    );
}

#[test]
fn completed_but_empty_turn_is_the_no_response_case() {
    let turn = AgentTurn {
        completed: true,
        assistant_text: "   ".to_string(),
        host_requests: host_requests(&[
            "host/call:project.mcp_config",
            "host/call:runtime.set_result",
        ]),
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    let outcome = agent_turn_outcome(&turn);
    let error = agent_turn_command_error(&outcome, value).expect("empty turn must fail");
    assert_eq!(error.exit_code, exit::NO_RESPONSE);
    // bc#5230: the `[no-response]` sentinel is preserved (the runner routes
    // on it), the raw trace is demoted to the compact pointer, and the full
    // ordered trace survives in the structured `host_requests` array.
    let message = error.value["error"]
        .as_str()
        .expect("no-response error text");
    assert!(message.contains("[no-response]"), "{message}");
    assert!(message.contains("2 host requests recorded"), "{message}");
    assert!(
        !message.contains("host/call:project.mcp_config -> host/call:runtime.set_result"),
        "raw host-request trace must not be inlined: {message}"
    );
    assert_eq!(
        error.value["host_requests"],
        serde_json::json!([
            {"operation": "host/call:project.mcp_config", "trace": null},
            {"operation": "host/call:runtime.set_result", "trace": null}
        ])
    );
}

#[test]
fn incomplete_command_error_preserves_structured_trace() {
    let turn = AgentTurn {
        completed: false,
        assistant_text: "partial".to_string(),
        ttft_ms: Some(1),
        incomplete_reason: Some("inactivity_timeout".to_string()),
        tool_calls: vec!["look".to_string(), "edit".to_string()],
        host_requests: host_requests(&["host/call:runtime.set_result"]),
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    let outcome = agent_turn_outcome(&turn);
    let error = agent_turn_command_error(&outcome, value).expect("structured command error");

    assert_eq!(error.exit_code, exit::ERROR);
    assert_eq!(outcome.kind, Some("agent_timeout"));
    // Human-first error text (F3): the machine reason is preserved in prose
    // and the full trace stays in the structured `host_requests` array, so
    // the string carries only a compact pointer, never the raw dump.
    let message = outcome.error.as_deref().expect("incomplete error text");
    assert!(
        message.starts_with("The agent went idle without producing a response"),
        "error should lead with a human explanation: {message}"
    );
    assert!(message.contains("machine reason: inactivity_timeout"));
    assert!(message.contains("1 host request recorded"));
    assert!(
        !message.contains("host/call:runtime.set_result"),
        "raw trace must not be inlined into the user-facing error: {message}"
    );
    assert_eq!(error.value["completed"], serde_json::json!(false));
    assert_eq!(
        error.value["outcome_kind"],
        serde_json::json!("agent_timeout")
    );
    assert_eq!(
        error.value["incomplete_reason"],
        serde_json::json!("inactivity_timeout")
    );
    assert_eq!(
        error.value["tool_calls"],
        serde_json::json!(["look", "edit"])
    );
    assert_eq!(
        error.value["host_requests"],
        serde_json::json!([{"operation": "host/call:runtime.set_result", "trace": null}])
    );
}

#[test]
fn timeout_no_response_maps_to_agent_timeout() {
    // A genuine loss of contact (no terminal frame in the grace window) is
    // still scored as a timeout — the runner maps `agent_timeout` to
    // timedOut, polluting pass@1/reliability only when the run truly stalled.
    let turn = AgentTurn {
        completed: false,
        incomplete_reason: Some("inactivity_timeout_no_response".to_string()),
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    let outcome = agent_turn_outcome(&turn);
    let error = agent_turn_command_error(&outcome, value).expect("no-response turn must fail");
    assert_eq!(error.exit_code, exit::ERROR);
    assert_eq!(
        error.value["outcome_kind"],
        serde_json::json!("agent_timeout")
    );
    assert_eq!(
        error.value["incomplete_reason"],
        serde_json::json!("inactivity_timeout_no_response")
    );
}

#[test]
fn a_turn_that_never_reached_a_model_says_so_in_the_envelope() {
    let turn = AgentTurn {
        completed: false,
        incomplete_reason: Some("wall_clock_timeout".to_string()),
        llm_call_count: 0,
        iteration_attempts: 0,
        wall_clock_ms: 60_000,
        physical_usage: Some(burin_tui_session_core::LiveUsageSnapshot {
            checkpoint: burin_tui_util::usage_store::UsageCheckpoint::default(),
            usage_unknown_calls: Some(0),
        }),
        ..Default::default()
    };
    assert_eq!(turn.observed_llm_call_attempts(), 0, "guard the premise");

    let outcome = agent_turn_outcome(&turn);
    assert_eq!(outcome.kind, Some("agent_timeout"));
    let message = outcome.error.expect("a cut turn must carry an explanation");
    assert!(
        message.contains("before it ever called a model"),
        "got: {message}"
    );
    assert!(!message.contains("The agent ran past"), "got: {message}");
    // The machine reason stays visible for anything routing on it.
    assert!(message.contains("wall_clock_timeout"), "got: {message}");
}

#[test]
fn a_turn_cut_after_a_model_call_still_reads_as_an_agent_timeout() {
    let turn = AgentTurn {
        completed: false,
        incomplete_reason: Some("wall_clock_timeout".to_string()),
        llm_call_count: 3,
        iteration_attempts: 3,
        first_provider_dispatch: Some(serde_json::json!({"call": {"callId": "physical-1"}})),
        wall_clock_ms: 60_000,
        ..Default::default()
    };
    let message = agent_turn_outcome(&turn)
        .error
        .expect("a cut turn must carry an explanation");
    assert!(message.contains("The agent ran past"), "got: {message}");
    assert!(
        !message.contains("before it ever called a model"),
        "got: {message}"
    );
}

#[test]
fn wall_clock_timeout_maps_to_agent_timeout() {
    let turn = AgentTurn {
        completed: false,
        incomplete_reason: Some("wall_clock_timeout".to_string()),
        wall_clock_ms: 1_000,
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    let outcome = agent_turn_outcome(&turn);
    let error = agent_turn_command_error(&outcome, value).expect("wall timeout must fail");

    assert_eq!(error.exit_code, exit::ERROR);
    assert_eq!(outcome.kind, Some("agent_timeout"));
    assert_eq!(
        error.value["outcome_kind"],
        serde_json::json!("agent_timeout")
    );
    assert_eq!(
        error.value["incomplete_reason"],
        serde_json::json!("wall_clock_timeout")
    );
    assert!(
        error.value["error"]
            .as_str()
            .is_some_and(|message| message.contains("wall_clock_timeout")),
        "structured error should preserve the concrete timeout reason: {}",
        error.value
    );
}

#[test]
fn timeout_with_terminal_response_is_scored_by_real_outcome_not_timed_out() {
    // The fix: a terminal response captured during the post-timeout grace
    // window means the turn completed (slow, not stalled). It must score by
    // its real outcome — here, present assistant text => success — and must
    // NOT carry an `agent_timeout`/`agent_incomplete` outcome_kind.
    let turn = AgentTurn {
        completed: true,
        assistant_text: "the answer".to_string(),
        incomplete_reason: Some("inactivity_timeout_with_terminal_status".to_string()),
        prompt_result: Some(serde_json::json!({ "stopReason": "end_turn" })),
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    let outcome = agent_turn_outcome(&turn);
    assert!(
        agent_turn_command_error(&outcome, value.clone()).is_none(),
        "a slow-but-valid completion must not be a command error"
    );
    // The boundary marker is still surfaced for observability.
    assert_eq!(
        value["incomplete_reason"],
        serde_json::json!("inactivity_timeout_with_terminal_status")
    );
}

#[test]
fn captured_budget_exhausted_is_its_own_outcome_not_a_timeout() {
    // A hard budget ceiling reported at the timeout boundary is a real
    // terminal status: outcome_kind=budget_exhausted (NOT agent_timeout), so
    // the runner does not count it as timedOut.
    let turn = AgentTurn {
        completed: true,
        assistant_text: "partial work".to_string(),
        incomplete_reason: Some("inactivity_timeout_with_terminal_status".to_string()),
        budget_exhausted: Some(BudgetExhaustedStatus {
            kind: Some("llm_cost_usd".to_string()),
            cost_usd: Some(1.05),
            ..Default::default()
        }),
        host_requests: host_requests(&[
            "host/call:project.mcp_config",
            "host/call:runtime.pipeline_input",
            "host/call:runtime.set_result",
        ]),
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    let outcome = agent_turn_outcome(&turn);
    let error =
        agent_turn_command_error(&outcome, value).expect("budget exhaustion is a terminal error");
    assert_eq!(error.exit_code, exit::ERROR);
    assert_eq!(outcome.kind, Some("budget_exhausted"));
    // bc#5230: human ceiling text leads; the raw trace is demoted to the
    // compact pointer and preserved in the structured `host_requests` array.
    let message = error.value["error"].as_str().expect("budget error text");
    assert!(message.contains("hard budget ceiling"), "{message}");
    assert!(message.contains("3 host requests recorded"), "{message}");
    assert!(
        !message.contains("host/call:project.mcp_config -> host/call:runtime.pipeline_input"),
        "raw host-request trace must not be inlined: {message}"
    );
    assert_eq!(
        error.value["host_requests"],
        serde_json::json!([
            {"operation": "host/call:project.mcp_config", "trace": null},
            {"operation": "host/call:runtime.pipeline_input", "trace": null},
            {"operation": "host/call:runtime.set_result", "trace": null}
        ])
    );
    assert_eq!(
        outcome.budget_exhausted,
        Some(serde_json::json!({ "kind": "llm_cost_usd", "cost_usd": 1.05 }))
    );
    assert_eq!(
        error.value["outcome_kind"],
        serde_json::json!("budget_exhausted"),
        "budget exhaustion must NOT be scored as a timeout"
    );
    assert_eq!(
        error.value["budget_exhausted"],
        serde_json::json!({ "kind": "llm_cost_usd", "cost_usd": 1.05 })
    );
}

/// A review stopped inside its first iteration reported
/// "spend: $0.0000" while the session had spent $1.66 of a $1.50 ceiling.
#[test]
fn budget_message_names_the_session_spend_the_ceiling_judged() {
    let turn = AgentTurn {
        budget_exhausted: Some(BudgetExhaustedStatus {
            kind: Some("total_budget_usd".to_string()),
            cost_usd: Some(0.0),
            session_cost_usd: Some(1.657346),
            ..Default::default()
        }),
        ..Default::default()
    };
    let message = budget_exhausted_message(&turn);
    assert!(message.contains("spend: $1.6573"), "{message}");
}

#[test]
fn typed_natural_completion_is_not_overridden_by_budget_metadata() {
    let turn = AgentTurn {
        completed: true,
        assistant_text: "verified answer".to_string(),
        budget_exhausted: Some(BudgetExhaustedStatus {
            kind: Some("max_iterations".to_string()),
            cost_usd: Some(0.02),
            ..Default::default()
        }),
        terminal_outcome: Some(serde_json::json!({
            "schema": "harn.agent_terminal.v1",
            "kind": "natural",
            "owner": "agent",
            "reason": "sentinel"
        })),
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    let outcome = agent_turn_outcome(&turn);

    assert!(
        agent_turn_command_error(&outcome, value.clone()).is_none(),
        "a typed natural completion with a real response must exit successfully"
    );
    assert_eq!(
        value["budget_exhausted"],
        serde_json::json!({"kind": "max_iterations", "cost_usd": 0.02}),
        "the observed ceiling remains structured run metadata"
    );
}

#[test]
fn completed_turn_with_text_succeeds() {
    let turn = AgentTurn {
        completed: true,
        assistant_text: "done".to_string(),
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    let outcome = agent_turn_outcome(&turn);
    assert!(agent_turn_command_error(&outcome, value).is_none());
}

#[test]
fn required_tool_call_events_fail_closed_after_llm_attempt_without_events() {
    let turn = AgentTurn {
        completed: true,
        assistant_text: "Done.\n\n<done>##DONE##</done>".to_string(),
        llm_call_count: 1,
        iteration_attempts: 1,
        host_requests: host_requests(&["host/call:runtime.pipeline_input"]),
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    let outcome = agent_turn_outcome_with_requirements(
        &turn,
        AgentTurnOutcomeRequirements {
            require_tool_call_events: true,
            ..Default::default()
        },
    );
    let error = agent_turn_command_error(&outcome, value)
        .expect("missing required tool path must fail closed");
    assert_eq!(error.exit_code, exit::ERROR);
    assert_eq!(outcome.kind, Some("tool_path_not_exercised"));
    assert_eq!(
        error.value["outcome_kind"],
        serde_json::json!("tool_path_not_exercised")
    );
    assert_eq!(error.value["tool_call_events"], serde_json::json!([]));
    assert!(error.value["error"]
        .as_str()
        .is_some_and(|message| message.contains("zero tool_call_events")));
    // bc#5230: the raw trace is demoted to the compact pointer; the full
    // ordered trace survives in the structured `host_requests` array.
    assert!(error.value["error"]
        .as_str()
        .is_some_and(|message| message.contains("1 host request recorded")));
    assert!(
        error.value["error"]
            .as_str()
            .is_some_and(|message| !message.contains("host/call:runtime.pipeline_input")),
        "raw host-request trace must not be inlined into the user-facing error"
    );
    assert_eq!(
        error.value["host_requests"],
        serde_json::json!([{"operation": "host/call:runtime.pipeline_input", "trace": null}])
    );
}

#[test]
fn required_tool_call_events_succeeds_with_tool_event() {
    let turn = AgentTurn {
        completed: true,
        assistant_text: "Done.\n\n<done>##DONE##</done>".to_string(),
        llm_call_count: 1,
        iteration_attempts: 1,
        tool_call_events: vec![ToolCallEvent {
            tool_call_id: "call-1".to_string(),
            tool_name: "ask_user".to_string(),
            status: "completed".to_string(),
            event: "tool_call_update".to_string(),
            assistant_message_index: 0,
            raw_input: None,
            raw_output: None,
            error_category: None,
            mutation_status: None,
        }],
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    let outcome = agent_turn_outcome_with_requirements(
        &turn,
        AgentTurnOutcomeRequirements {
            require_tool_call_events: true,
            ..Default::default()
        },
    );
    assert!(
        agent_turn_command_error(&outcome, value).is_none(),
        "a completed turn with a canonical tool event satisfies the probe contract"
    );
}

#[test]
fn required_tool_call_events_does_not_mask_no_response() {
    let turn = AgentTurn {
        completed: true,
        assistant_text: "   ".to_string(),
        llm_call_count: 1,
        iteration_attempts: 1,
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    let outcome = agent_turn_outcome_with_requirements(
        &turn,
        AgentTurnOutcomeRequirements {
            require_tool_call_events: true,
            ..Default::default()
        },
    );
    let error = agent_turn_command_error(&outcome, value).expect("empty turn must fail");
    assert_eq!(error.exit_code, exit::NO_RESPONSE);
    assert_eq!(outcome.kind, Some("no_response"));
    assert_eq!(
        error.value["outcome_kind"],
        serde_json::json!("no_response")
    );
}
// MARK: bc#8492 — completion and stop reason are separate answers

/// Build the completion gate's receipt as the pipeline writes it.
fn receipt(any_verification_ran: bool, gate_passed: bool, saw_write: bool) -> Value {
    serde_json::json!({
        "stop_decision": {"accepted": true},
        "gate_passed": gate_passed,
        "gate_reason": if gate_passed { "verified_after_write" } else { "failed_verification" },
        "product_session": {
            "any_verification_ran": any_verification_ran,
            "saw_write": saw_write,
        }
    })
}

fn receipt_with_terminal(
    any_verification_ran: bool,
    gate_passed: bool,
    gate_reason: &str,
    saw_write: bool,
    terminal_kind: &str,
    terminal_reason: &str,
    terminal_owner: &str,
) -> Value {
    serde_json::json!({
        "stop_decision": {"accepted": true},
        "gate_passed": gate_passed,
        "gate_reason": gate_reason,
        "product_session": {
            "any_verification_ran": any_verification_ran,
            "saw_write": saw_write,
        },
        "terminal": {
            "kind": terminal_kind,
            "reason": terminal_reason,
            "owner": terminal_owner,
        }
    })
}

/// The issue's exact measured run: the work landed and a verification ran,
/// but the completion gate still reported `missing_verification` before the
/// judge cap ended the loop. The record must preserve that absent verdict
/// separately from the producer-owned reason the loop stopped.
#[test]
fn a_judge_cap_stop_records_the_stop_without_calling_the_work_failed() {
    let turn = AgentTurn {
        completed: false,
        assistant_text: "All three tests pass.".to_string(),
        incomplete_reason: Some("agent_terminal_completion_unverified".to_string()),
        completion_receipt: Some(receipt_with_terminal(
            true,
            false,
            "missing_verification",
            true,
            "completion_unverified",
            "turn_end_judge_cap_reached",
            "policy",
        )),
        ..Default::default()
    };
    let outcome = agent_turn_outcome(&turn);
    assert_eq!(outcome.terminal.completion, Completion::Unverified);
    assert_eq!(outcome.terminal.completion_source, "completion_receipt");
    assert_eq!(
        outcome.terminal.stop_reason, "turn_end_judge_cap_reached",
        "the producer-owned stop reason must not be replaced by the host's completion classification"
    );
    assert_eq!(outcome.terminal.stop_owner, StopOwner::Governor);
    assert!(
        outcome.terminal.work_landed,
        "the run edited the workspace, and a scorer must be able to tell it \
         from a run that did nothing and was equally unchecked"
    );
    assert_eq!(outcome.terminal.work_landed_source, "completion_receipt");
}

/// bc#9547: a repository commit check that timed out or could not start is an
/// absent verdict, not a refusal. The turn ended naturally, and the record
/// must still say nothing verified it.
#[test]
fn an_unmeasured_repository_commit_check_reads_unverified() {
    let turn = AgentTurn {
        completed: true,
        assistant_text: "Added the module and the tests pass.".to_string(),
        completion_receipt: Some(receipt_with_terminal(
            true,
            false,
            "required_checks_unmeasured",
            true,
            "natural",
            "done",
            "agent",
        )),
        ..Default::default()
    };
    let outcome = agent_turn_outcome(&turn);
    assert_eq!(outcome.terminal.completion, Completion::Unverified);
    assert_eq!(outcome.terminal.completion_source, "completion_receipt");
}

/// A product refusal remains incomplete and exits non-zero even with passing tests.
#[test]
fn a_refused_completion_reads_not_finished() {
    let turn = AgentTurn {
        completed: false,
        assistant_text: "Added the module and the tests pass.".to_string(),
        incomplete_reason: Some("agent_terminal_policy_stop".to_string()),
        completion_receipt: Some(receipt_with_terminal(
            true,
            false,
            "required_checks_failed",
            true,
            "policy_stop",
            "missing_visible_reply",
            "policy",
        )),
        ..Default::default()
    };
    let outcome = agent_turn_outcome(&turn);
    assert_eq!(outcome.terminal.completion, Completion::Incomplete);
    assert_eq!(outcome.terminal.stop_reason, "missing_visible_reply");
    let value = agent_turn_to_value(&turn, "task");
    let error =
        agent_turn_command_error(&outcome, value).expect("a refused completion must not exit zero");
    assert_eq!(error.exit_code, exit::ERROR);
}

/// The distinction the whole record exists for: a verifier that ran and
/// said no is not a verifier that never ran.
#[test]
fn a_verifier_that_ran_and_failed_is_incomplete_not_unverified() {
    let turn = AgentTurn {
        completed: false,
        incomplete_reason: Some("agent_terminal_completion_unverified".to_string()),
        completion_receipt: Some(receipt(true, false, true)),
        ..Default::default()
    };
    let outcome = agent_turn_outcome(&turn);
    assert_eq!(
        outcome.terminal.completion,
        Completion::Incomplete,
        "a check that ran and refused is a verdict; absence of a check is not"
    );
}

/// A read-only or conversational task may be accepted by the gate without
/// invoking a verifier. The gate decision remains true, but the completion
/// record must not turn that missing measurement into a verified claim.
#[test]
fn a_passing_gate_without_verification_is_unverified() {
    let turn = AgentTurn {
        completed: true,
        assistant_text: "Here is the explanation you asked for.".to_string(),
        completion_receipt: Some(receipt(false, true, false)),
        ..Default::default()
    };
    let outcome = agent_turn_outcome(&turn);
    assert_eq!(outcome.terminal.completion, Completion::Unverified);
    assert_eq!(outcome.terminal.completion_source, "completion_receipt");
    assert!(!outcome.terminal.work_landed);
    assert_eq!(outcome.terminal.work_landed_source, "completion_receipt");
}

/// The scoring hole this field closes: two runs that both report no
/// verification, one of which never touched the workspace.
#[test]
fn an_unverified_run_that_changed_nothing_is_distinguishable() {
    let did_work = AgentTurn {
        completed: false,
        incomplete_reason: Some("agent_terminal_completion_unverified".to_string()),
        completion_receipt: Some(receipt(false, false, true)),
        ..Default::default()
    };
    let did_nothing = AgentTurn {
        completed: false,
        incomplete_reason: Some("agent_terminal_completion_unverified".to_string()),
        completion_receipt: Some(receipt(false, false, false)),
        ..Default::default()
    };
    let a = agent_turn_outcome(&did_work).terminal;
    let b = agent_turn_outcome(&did_nothing).terminal;
    assert_eq!(a.completion, b.completion, "both are equally unchecked");
    assert!(a.work_landed);
    assert!(!b.work_landed);
    assert_eq!(
        b.work_landed_source, "completion_receipt",
        "a measured false must not read as an unknown one"
    );
}

/// Without a receipt the run was not checked, and the record says so rather
/// than defaulting to a completion nobody established.
#[test]
fn a_stopped_run_with_no_receipt_is_unverified() {
    let turn = AgentTurn {
        completed: false,
        incomplete_reason: Some("agent_terminal_completion_unverified".to_string()),
        ..Default::default()
    };
    let terminal = agent_turn_outcome(&turn).terminal;
    assert_eq!(terminal.completion, Completion::Unverified);
    assert_eq!(terminal.completion_source, "none");
}

/// A turn cut off by its time limit writes no receipt and no final answer. Its
/// applied edits are still the operator's to keep or review, so the record
/// reports them instead of "nothing landed" and a bare time-limit sentence.
#[test]
fn a_time_limit_stop_reports_the_work_it_landed() {
    let call = |id: &str, mutation, data: Value| ToolCallEvent {
        tool_call_id: id.to_string(),
        tool_name: "edit".to_string(),
        status: "completed".to_string(),
        event: "tool_call_update".to_string(),
        assistant_message_index: 0,
        raw_input: None,
        raw_output: Some(json!({ "data": data })),
        error_category: None,
        mutation_status: Some(mutation),
    };
    let turn = AgentTurn {
        completed: false,
        incomplete_reason: Some("wall_clock_timeout".to_string()),
        llm_call_count: 3,
        tool_call_events: vec![
            call(
                "a",
                ToolMutationStatus::Applied,
                json!({"changed_paths": ["inventory/stock.py"]}),
            ),
            call(
                "b",
                ToolMutationStatus::Unknown,
                json!({
                    "run_outcome": {"schema": "burin.tool_run_outcome.v1", "intent": "test", "command_status": "succeeded"},
                    "test_outcome": {"execution": "executed", "status": "passed", "passed": 9, "failed": 0, "errors": 0},
                }),
            ),
        ],
        ..Default::default()
    };
    let outcome = agent_turn_outcome(&turn);
    assert!(outcome.terminal.work_landed);
    assert_eq!(outcome.terminal.work_landed_source, "tool_events");
    let error = outcome.error.expect("a cut-off turn explains itself");
    assert!(
        error.contains(
            "Before stopping, the agent changed inventory/stock.py. The last test run passed."
        ),
        "{error}"
    );

    let mut idle = AgentTurn {
        tool_call_events: Vec::new(),
        ..turn
    };
    let outcome = agent_turn_outcome(&idle);
    assert!(!outcome.terminal.work_landed);
    assert_eq!(outcome.terminal.work_landed_source, "tool_events");
    assert!(!outcome.error.unwrap().contains("Before stopping"));

    // An edit still in flight at the cut may have written without reporting.
    idle.tool_call_events.push(ToolCallEvent {
        status: "failed".to_string(),
        error_category: Some("abandoned_at_loop_exit".to_string()),
        ..call("c", ToolMutationStatus::Unknown, json!({}))
    });
    let outcome = agent_turn_outcome(&idle);
    assert_eq!(outcome.terminal.work_landed_source, "unknown");
    assert!(outcome.error.unwrap().contains("still running"));

    // A finished call whose mutation status is Unknown, with no abandon marker
    // and nothing applied, may have written too: the record must not say false.
    idle.tool_call_events = vec![call("d", ToolMutationStatus::Unknown, json!({}))];
    let outcome = agent_turn_outcome(&idle);
    assert!(!outcome.terminal.work_landed);
    assert_eq!(outcome.terminal.work_landed_source, "unknown");
}

/// A completion verdict answers what the work achieved. It must not
/// manufacture an answer the caller never received.
#[test]
fn a_completion_verdict_does_not_override_a_missing_response() {
    let turn = AgentTurn {
        completed: true,
        assistant_text: String::new(),
        completion_receipt: Some(receipt(true, true, true)),
        ..Default::default()
    };
    let outcome = agent_turn_outcome(&turn);
    assert_eq!(outcome.kind, Some("no_response"));
    let value = agent_turn_to_value(&turn, "task");
    let error = agent_turn_command_error(&outcome, value)
        .expect("a turn with no response stays an error whatever the gate said");
    assert_eq!(error.exit_code, exit::NO_RESPONSE);
}

/// No typed terminal reached the reader when its frame stream disappeared.
/// The fallback must still attribute that stop to the harness, not call it a
/// workflow governor and let a completion receipt erase the transport loss.
#[test]
fn a_completion_verdict_does_not_override_a_closed_frame_stream() {
    let turn = AgentTurn {
        completed: false,
        assistant_text: "Prior work was verified.".to_string(),
        incomplete_reason: Some("frame_stream_closed".to_string()),
        completion_receipt: Some(receipt(true, true, true)),
        ..Default::default()
    };
    let outcome = agent_turn_outcome(&turn);
    assert_eq!(outcome.terminal.stop_owner, StopOwner::Harness);
    let value = agent_turn_to_value(&turn, "task");
    assert!(agent_turn_command_error(&outcome, value).is_some());
}

/// The headline symptom: work done, checked, passing, and the process
/// exited non-zero because a governor ended the loop.
#[test]
fn a_governor_stop_on_verified_work_exits_zero() {
    let turn = AgentTurn {
        completed: false,
        assistant_text: "Fixed and verified.".to_string(),
        incomplete_reason: Some("turn_end_judge_cap_reached".to_string()),
        completion_receipt: Some(receipt_with_terminal(
            true,
            true,
            "verified_after_write",
            true,
            "policy_stop",
            "turn_end_judge_cap_reached",
            "policy",
        )),
        ..Default::default()
    };
    let outcome = agent_turn_outcome(&turn);
    assert_eq!(outcome.terminal.completion, Completion::Complete);
    let value = agent_turn_to_value(&turn, "task");
    assert!(
        agent_turn_command_error(&outcome, value).is_none(),
        "a governor stop does not turn verified work into an error"
    );
}

/// The other direction, so the rule above is not a blanket pass: an
/// unverified run keeps its non-zero exit.
#[test]
fn an_unverified_run_still_exits_non_zero() {
    let turn = AgentTurn {
        completed: false,
        assistant_text: "I think it works.".to_string(),
        incomplete_reason: Some("agent_terminal_completion_unverified".to_string()),
        completion_receipt: Some(receipt(false, false, true)),
        ..Default::default()
    };
    let outcome = agent_turn_outcome(&turn);
    let value = agent_turn_to_value(&turn, "task");
    let error = agent_turn_command_error(&outcome, value)
        .expect("unchecked work must not report itself as finished");
    assert_eq!(error.exit_code, exit::ERROR);
}

/// THE bc#9469 MEASURED CASE: the completion gate never ran
/// (`completion_unverified`, judge cap reached, owner governor) but the
/// receipt still carried `gate_passed: true` from an unrelated declared
/// verifier that had passed earlier. The terminal, not the stale receipt,
/// must decide: `completed`, `completion` and the exit code all read
/// unverified/non-zero.
#[test]
fn a_completion_unverified_terminal_is_not_overruled_by_a_stale_complete_receipt() {
    let turn = AgentTurn {
        completed: false,
        assistant_text: "All three tests pass.".to_string(),
        incomplete_reason: Some("agent_terminal_completion_unverified".to_string()),
        completion_receipt: Some(receipt_with_terminal(
            true,
            true,
            "verified_after_write",
            true,
            "completion_unverified",
            "turn_end_judge_cap_reached",
            "policy",
        )),
        ..Default::default()
    };
    let outcome = agent_turn_outcome(&turn);
    assert_eq!(outcome.terminal.completion, Completion::Unverified);
    assert_eq!(outcome.terminal.completion_source, "terminal_kind");
    assert_eq!(outcome.terminal.stop_owner, StopOwner::Governor);
    let mut value = agent_turn_to_value(&turn, "task");
    let error = agent_turn_command_error(&outcome, value.clone())
        .expect("a completion-unverified terminal must not exit zero");
    assert_eq!(error.exit_code, exit::ERROR);
    assert_eq!(error.value["completed"], serde_json::json!(false));
    attach_agent_turn_outcome(&outcome, &mut value);
    assert_eq!(
        value["completed"],
        serde_json::json!(false),
        "the envelope's `completed` field must agree with the exit code"
    );
}

/// THE FALSIFIER for bc#9469: a table over terminal kind x receipt
/// completion asserts `completed == (exit == 0)` for every row, including
/// the observed one above.
#[test]
fn completed_and_exit_code_agree_over_every_terminal_kind_and_receipt_row() {
    struct Row {
        terminal_kind: &'static str,
        terminal_owner: &'static str,
        any_verification_ran: bool,
        gate_passed: bool,
    }
    let rows = [
        // The observed row: the completion gate never ran, but the receipt
        // still says the (unrelated, earlier) gate passed.
        Row {
            terminal_kind: "completion_unverified",
            terminal_owner: "policy",
            any_verification_ran: true,
            gate_passed: true,
        },
        Row {
            terminal_kind: "completion_unverified",
            terminal_owner: "policy",
            any_verification_ran: false,
            gate_passed: false,
        },
        // A governor stop on genuinely verified work is not the same
        // shape: the receipt's `Complete` here is answering the SAME
        // question the terminal's stop reason names, so it wins.
        Row {
            terminal_kind: "policy_stop",
            terminal_owner: "policy",
            any_verification_ran: true,
            gate_passed: true,
        },
        Row {
            terminal_kind: "policy_stop",
            terminal_owner: "policy",
            any_verification_ran: true,
            gate_passed: false,
        },
        Row {
            terminal_kind: "policy_no_progress",
            terminal_owner: "policy",
            any_verification_ran: false,
            gate_passed: false,
        },
        Row {
            terminal_kind: "user_cancelled",
            terminal_owner: "user",
            any_verification_ran: true,
            gate_passed: false,
        },
    ];

    for row in rows {
        let turn = AgentTurn {
            completed: false,
            assistant_text: "Some work.".to_string(),
            incomplete_reason: Some(format!("agent_terminal_{}", row.terminal_kind)),
            completion_receipt: Some(receipt_with_terminal(
                row.any_verification_ran,
                row.gate_passed,
                if row.gate_passed {
                    "verified_after_write"
                } else {
                    "missing_verification"
                },
                true,
                row.terminal_kind,
                "turn_end_judge_cap_reached",
                row.terminal_owner,
            )),
            ..Default::default()
        };
        let outcome = agent_turn_outcome(&turn);
        let mut value = agent_turn_to_value(&turn, "task");
        let exits_zero = agent_turn_command_error(&outcome, value.clone()).is_none();
        attach_agent_turn_outcome(&outcome, &mut value);
        let completed = value["completed"]
            .as_bool()
            .expect("attach_agent_turn_outcome always writes a bool `completed`");
        assert_eq!(
            completed, exits_zero,
            "terminal_kind={} owner={} any_verification_ran={} gate_passed={}: \
                     completed={completed} exits_zero={exits_zero}",
            row.terminal_kind, row.terminal_owner, row.any_verification_ran, row.gate_passed
        );
    }
}

/// The envelope carries both answers and what decided each, since the
/// scorer reads the record rather than re-deriving it.
#[test]
fn the_envelope_names_both_answers_and_their_sources() {
    let turn = AgentTurn {
        completed: false,
        incomplete_reason: Some("agent_terminal_completion_unverified".to_string()),
        completion_receipt: Some(receipt_with_terminal(
            true,
            false,
            "missing_verification",
            true,
            "completion_unverified",
            "turn_end_judge_cap_reached",
            "policy",
        )),
        ..Default::default()
    };
    let outcome = agent_turn_outcome(&turn);
    let mut value = agent_turn_to_value(&turn, "task");
    attach_agent_turn_outcome(&outcome, &mut value);
    let object = value.as_object().expect("envelope is an object");
    assert_eq!(object["completion"], serde_json::json!("unverified"));
    assert_eq!(
        object["completion_source"],
        serde_json::json!("completion_receipt")
    );
    assert_eq!(
        object["stop_reason"],
        serde_json::json!("turn_end_judge_cap_reached")
    );
    assert_eq!(object["stop_owner"], serde_json::json!("governor"));
    assert_eq!(object["work_landed"], serde_json::json!(true));
    assert_eq!(
        object["outcome_kind"],
        serde_json::json!("agent_incomplete"),
        "the routing vocabulary is unchanged; the record is what is new"
    );
}

/// A timeout is a fact about what reached the harness, not about the work,
/// and it keeps its own owner.
#[test]
fn a_timeout_is_owned_by_the_harness_not_a_governor() {
    for reason in ["wall_clock_timeout", "agent_terminal_wall_clock_timeout"] {
        let turn = AgentTurn {
            completed: false,
            incomplete_reason: Some(reason.to_string()),
            ..Default::default()
        };
        let outcome = agent_turn_outcome(&turn);
        assert_eq!(outcome.kind, Some("agent_timeout"));
        assert_eq!(outcome.terminal.stop_owner, StopOwner::Harness);
    }
}

/// An ordinary successful run is unchanged: it completes, the agent owns
/// the stop, and nothing new makes it an error.
#[test]
fn an_ordinary_successful_turn_is_complete_and_owned_by_the_agent() {
    let turn = AgentTurn {
        completed: true,
        assistant_text: "Done.".to_string(),
        ..Default::default()
    };
    let outcome = agent_turn_outcome(&turn);
    assert_eq!(outcome.kind, None);
    assert_eq!(outcome.terminal.completion, Completion::Complete);
    assert_eq!(outcome.terminal.completion_source, "turn_status");
    assert_eq!(outcome.terminal.stop_owner, StopOwner::Agent);
}

// MARK: bc#9669 — a declared verifier that did not pass decides completion

fn declared_verifier_receipt(passed: bool, any_ran: bool) -> Value {
    serde_json::json!({
        "stop_decision": {"accepted": true},
        "gate_passed": passed,
        "gate_reason": if passed { "verified_after_write" } else { "failed_verification" },
        "product_session": {
            "any_verification_ran": any_ran,
            "saw_write": true,
            "declared_verify_command": "cargo test",
            "declared_verify_command_source": "cli",
            "declared_verifier_passed": passed,
        }
    })
}

/// Nobody reads along in an unattended run, so a script must see the red check.
#[test]
fn a_run_that_ends_over_a_red_check_fails_and_names_it() {
    let mut receipt = declared_verifier_receipt(false, true);
    receipt["failed_check"] = serde_json::json!("cargo test");
    let turn = AgentTurn {
        completed: true,
        assistant_text: "Done. The fix is in.".to_string(),
        completion_receipt: Some(receipt),
        ..Default::default()
    };
    let outcome = agent_turn_outcome(&turn);
    assert_eq!(outcome.kind, Some("agent_incomplete"));
    assert_eq!(
        outcome.error.as_deref(),
        Some("The run ended, but its checks did not pass. `cargo test` still fails.")
    );
    assert_eq!(outcome.terminal.completion, Completion::Incomplete);
    assert_eq!(outcome.terminal.completion_source, "completion_receipt");
    let mut value = agent_turn_to_value(&turn, "task");
    assert_eq!(value["completed"], serde_json::json!(false));
    assert_eq!(value["incomplete_reason"], "check_failed");
    attach_agent_turn_outcome(&outcome, &mut value);
    assert_eq!(value["completed"], serde_json::json!(false));
    assert_eq!(value["end_reason"], "incomplete");
    let error = agent_turn_command_error(&outcome, value).expect("a red check must not exit zero");
    assert_eq!(error.exit_code, exit::ERROR);
}

/// A limit is named in plain words, with the red check if there was one. Nobody
/// is there to say "continue" to.
#[test]
fn a_run_stopped_at_a_limit_names_the_limit_and_the_red_check() {
    for (kind, limit) in [
        ("max_iterations", "Stopped at the step limit."),
        ("deadline", "Stopped at the time limit for one message."),
        (
            "token_budget",
            "Stopped at the token limit for one message.",
        ),
        ("total_budget_usd", "agent turn hit a hard budget ceiling"),
    ] {
        for failed_check in ["", "npm test"] {
            let mut receipt = declared_verifier_receipt(false, true);
            receipt["stop_decision"]["accepted"] = Value::Null;
            receipt["failed_check"] = serde_json::json!(failed_check);
            let turn = AgentTurn {
                completed: false,
                assistant_text: "Still working.".to_string(),
                budget_exhausted: Some(BudgetExhaustedStatus {
                    kind: Some(kind.to_string()),
                    ..Default::default()
                }),
                completion_receipt: (!failed_check.is_empty()).then_some(receipt),
                ..Default::default()
            };
            let outcome = agent_turn_outcome(&turn);
            let message = outcome.error.clone().expect("a limit is an error");
            assert_eq!(outcome.kind, Some("budget_exhausted"));
            assert!(message.starts_with(limit), "{message}");
            assert!(!message.contains("continue"), "{message}");
            assert_eq!(
                message.contains("`npm test` still fails."),
                !failed_check.is_empty(),
                "{message}"
            );
            let error = agent_turn_command_error(&outcome, agent_turn_to_value(&turn, "task"))
                .expect("a limit must not exit zero");
            assert_eq!(error.exit_code, exit::ERROR);
        }
    }
}

#[test]
fn an_accepted_stop_without_a_check_is_explicitly_unverified() {
    let turn = AgentTurn {
        completed: true,
        assistant_text: "Done.".to_string(),
        completion_receipt: Some(declared_verifier_receipt(false, false)),
        ..Default::default()
    };
    let outcome = agent_turn_outcome(&turn);
    assert_eq!(outcome.terminal.completion, Completion::Unverified);
    assert!(agent_turn_command_error(&outcome, agent_turn_to_value(&turn, "task")).is_none());
}

/// DIRECTION CONTROL: a declared verifier that passed changes nothing.
#[test]
fn a_passing_declared_verifier_still_completes_and_exits_zero() {
    let turn = AgentTurn {
        completed: true,
        assistant_text: "Done.".to_string(),
        completion_receipt: Some(declared_verifier_receipt(true, true)),
        ..Default::default()
    };
    let outcome = agent_turn_outcome(&turn);
    assert_eq!(outcome.kind, None);
    assert_eq!(outcome.terminal.completion, Completion::Complete);
    let mut value = agent_turn_to_value(&turn, "task");
    attach_agent_turn_outcome(&outcome, &mut value);
    assert_eq!(value["completed"], serde_json::json!(true));
    assert!(agent_turn_command_error(&outcome, agent_turn_to_value(&turn, "task")).is_none());
}

/// A spend stop names the cap and the setting that armed it, so the person
/// who passed `--max-spend-usd` reads which number stopped the run.
#[test]
fn a_cost_stop_names_the_cap_and_the_setting_that_armed_it() {
    // `total_budget_usd` is the pre-call projection refusal a tiny cap hits.
    for kind in ["llm_cost_usd", "total_budget_usd"] {
        let turn = AgentTurn {
            budget_exhausted: Some(BudgetExhaustedStatus {
                kind: Some(kind.to_string()),
                session_cost_usd: Some(0.0213),
                ..Default::default()
            }),
            spend_ceiling: Some(burin_tui_engine::spend_ceiling_report(
                &burin_tui_engine::BudgetConfig::default().with_command_line_cost(Some(0.02)),
            )),
            ..Default::default()
        };
        let message = budget_exhausted_message(&turn);
        assert!(message.starts_with("Stopped at the spend cap"), "{message}");
        assert!(message.contains("spent $0.0213"), "{message}");
        assert!(
            message.contains("$0.0200 cap set by --max-spend-usd"),
            "{message}"
        );
    }
}
