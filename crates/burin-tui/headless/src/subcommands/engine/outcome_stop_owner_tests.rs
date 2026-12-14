//! Guards for producer-owned stops that completion evidence cannot erase.

use super::*;
use crate::engine_driver::BudgetExhaustedStatus;
use crate::subcommands::engine::agent_turn_to_value;

#[test]
fn terminal_notice_omits_ambiguous_attempt_evidence() {
    for (calls, iterations) in [(0, 1), (2, 2), (0, 0)] {
        let turn = AgentTurn {
            llm_call_count: calls,
            iteration_attempts: iterations,
            terminal_outcome: Some(serde_json::json!({
                "kind": "provider_error",
                "terminalClass": "provider_unavailable"
            })),
            ..Default::default()
        };
        let notice = incomplete_message(&turn, AgentTurnOutcomeRequirements::default());
        assert!(!notice.contains("recorded attempt"), "{notice}");
        assert!(!notice.contains("asked the model"), "{notice}");
    }
}

fn budget_cut_turn(verified: bool) -> AgentTurn {
    AgentTurn {
        completed: false,
        assistant_text: "The work landed before the iteration limit.".to_string(),
        incomplete_reason: Some("budget_exhausted_max_iterations".to_string()),
        budget_exhausted: Some(BudgetExhaustedStatus {
            kind: Some("max_iterations".to_string()),
            ..Default::default()
        }),
        completion_receipt: Some(serde_json::json!({
            "stop_decision": {"accepted": true},
            "gate_passed": verified,
            "gate_reason": if verified { "verified_after_write" } else { "missing_verification" },
            "product_session": {
                "any_verification_ran": verified,
                "saw_write": true,
            },
            "terminal": {
                "kind": "policy_budget",
                "reason": "max_iterations",
                "owner": "policy",
            }
        })),
        ..Default::default()
    }
}

#[test]
fn verified_budget_cut_projects_completion_without_a_failure_error() {
    let turn = budget_cut_turn(true);
    let outcome = agent_turn_outcome(&turn);
    let mut value = agent_turn_to_value(&turn, "task");
    attach_agent_turn_outcome(&outcome, &mut value);
    assert!(agent_turn_command_error(&outcome, value.clone()).is_none());
    assert_eq!(value["completed"], true);
    assert_eq!(value["completion"], "complete");
    assert_eq!(value["end_reason"], "completed_then_cut");
    assert!(value.get("error").is_none(), "{value}");
    assert_eq!(value["stop_owner"], "governor");
    assert_eq!(value["stop_reason"], "max_iterations");
    assert_eq!(value["budget_exhausted"]["kind"], "max_iterations");
}

#[test]
fn unverified_budget_cut_keeps_its_nonzero_failure_and_cut_evidence() {
    let turn = budget_cut_turn(false);
    let outcome = agent_turn_outcome(&turn);
    let mut value = agent_turn_to_value(&turn, "task");
    attach_agent_turn_outcome(&outcome, &mut value);
    let error = agent_turn_command_error(&outcome, value).expect("unverified cut must fail");
    assert_eq!(error.exit_code, exit::ERROR);
    assert_eq!(error.value["completed"], false);
    assert_eq!(error.value["completion"], "unverified");
    assert_eq!(error.value["end_reason"], "unverified");
    assert!(error.value.get("error").is_some());
    assert_eq!(error.value["stop_reason"], "max_iterations");
    assert_eq!(error.value["budget_exhausted"]["kind"], "max_iterations");
}

/// External and unknown stops are not a governor deciding when to stop
/// checking finished work. A stale or earlier green receipt must not launder
/// those failures into exit zero.
#[test]
fn a_completion_verdict_does_not_override_external_or_unknown_stops() {
    for (owner, expected_owner, terminal_kind) in [
        ("provider", StopOwner::Provider, "provider_error"),
        ("user", StopOwner::User, "user_cancelled"),
        ("future_terminal_owner", StopOwner::Unknown, "external_stop"),
    ] {
        let turn = AgentTurn {
            completed: false,
            assistant_text: "Prior work was verified.".to_string(),
            incomplete_reason: Some("prompt_error".to_string()),
            completion_receipt: Some(serde_json::json!({
                "gate_passed": true,
                "stop_decision": {"accepted": true},
                "gate_reason": "verified_after_write",
                "product_session": {
                    "any_verification_ran": true,
                    "saw_write": true,
                },
                "terminal": {
                    "kind": terminal_kind,
                    "reason": "stopped_externally",
                    "owner": owner,
                }
            })),
            ..Default::default()
        };
        let outcome = agent_turn_outcome(&turn);
        assert_eq!(outcome.terminal.completion, Completion::Complete);
        assert_eq!(outcome.terminal.stop_owner, expected_owner);
        let value = agent_turn_to_value(&turn, "task");
        assert!(
            agent_turn_command_error(&outcome, value).is_some(),
            "{owner} stop must remain an error"
        );
    }
}

/// bc#10615: a privacy-refused model route reached the headless operator as a
/// permission-policy stop. The typed refusal names the setting and the
/// controls a headless operator has.
#[test]
fn a_privacy_refused_model_request_names_the_privacy_setting() {
    let Some(burin_tui_protocol::AgentEventInfo::IterationEnd {
        provider_error: Some(refusal),
        ..
    }) = burin_tui_protocol::decode_agent_event(&serde_json::json!({
        "kind": "iteration_end",
        "iterationInfo": {"provider_error": {
            "category": "egress_blocked",
            "reason": "policy_denied",
            "provider": "openrouter",
            "model": "openai/gpt-5.6-sol",
        }},
    }))
    else {
        panic!("iteration_end carries the refusal");
    };
    let turn = AgentTurn {
        incomplete_reason: Some(
            "agent_terminal_runtime_error [tool_policy_rejected]: inference_boundary.training_unknown"
                .to_string(),
        ),
        inference_refusal: Some(refusal),
        key_rejection: None,
        ..Default::default()
    };
    let notice = incomplete_message(&turn, AgentTurnOutcomeRequirements::default());
    assert!(
        notice.starts_with(
            "Nothing was sent: your privacy setting does not allow requests to \
             `openrouter/openai/gpt-5.6-sol`."
        ),
        "{notice}"
    );
    assert!(notice.contains("--model"), "{notice}");
    assert!(!notice.contains("permission policy"), "{notice}");
    assert!(
        notice.contains("machine reason: agent_terminal_runtime_error"),
        "{notice}"
    );
}
