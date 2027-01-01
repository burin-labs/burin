use super::*;
use crate::engine_driver::{agent_turn_to_value, BudgetExhaustedStatus, HostRequestRecord};
use burin_tui_protocol::HarnAgentTerminalClass;
use burin_tui_session_core::{
    connection_failure_notice, incomplete_reason_summary, inference_route_refusal_summary,
    key_rejected_notice, policy_stop_remedy, runtime_exit_notice, turn_stop_notice,
    AbandonmentCause, AbandonmentEvidence, InferenceRefusalCause, ModelReach, PolicyStopSurface,
    StopEvidence, TerminalStop, TurnStopNotice,
};
use burin_tui_util::localization::{locale, Locale};
use serde_json::json;

#[test]
fn stop_messages_preserve_controls_and_evidence_in_every_locale() {
    const CHILD: &str = "BURIN_STOP_LOCALE_CHILD";
    if std::env::var_os(CHILD).is_none() {
        for (identifier, expected) in [
            ("en", Locale::En),
            ("es", Locale::Es),
            ("fr", Locale::Fr),
            ("de", Locale::De),
            ("pt-BR", Locale::PtBr),
            ("it", Locale::It),
            ("ja", Locale::Ja),
            ("ko", Locale::Ko),
            ("zh-Hans", Locale::ZhHans),
            ("ru", Locale::Ru),
        ] {
            let output = std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "subcommands::engine::outcome::localization_tests::stop_messages_preserve_controls_and_evidence_in_every_locale",
                    "--nocapture",
                ])
                .env(CHILD, format!("{expected:?}"))
                .env("BURIN_LOCALE", identifier)
                .output()
                .unwrap();
            let stdout = String::from_utf8_lossy(&output.stdout);
            assert!(
                output.status.success(),
                "{identifier}: {stdout}\n{}",
                String::from_utf8_lossy(&output.stderr)
            );
            assert!(
                stdout.contains("STOP_LOCALE_REACHED registry controls counts envelopes budgets"),
                "{identifier}: {stdout}"
            );
        }
        return;
    }
    assert_eq!(format!("{:?}", locale()), std::env::var(CHILD).unwrap());
    registry_notices();
    shared_evidence();
    headless_envelopes();
    budget_certainty();
    println!("STOP_LOCALE_REACHED registry controls counts envelopes budgets");
}

fn localized(key: &str) -> &str {
    let text = translate(key);
    assert!(!text.is_empty());
    if locale() != Locale::En {
        assert_ne!(text, key, "untranslated stop message: {key}");
    }
    text
}

fn assert_localized_prefix(rendered: &str, key: &str) {
    let text = localized(key);
    // A message may open with a value, such as the provider's name.
    if let Some((_, after_value)) = text.strip_prefix('{').and_then(|rest| rest.split_once('}')) {
        let literal = after_value.split('{').next().unwrap();
        assert!(!literal.is_empty());
        assert!(rendered.contains(literal), "{key}: {rendered}");
        return;
    }
    let prefix = text.split('{').next().unwrap();
    assert!(!prefix.is_empty());
    assert!(rendered.starts_with(prefix), "{key}: {rendered}");
}

fn assert_notice(row: &Value, notice: TurnStopNotice, selector: Option<&str>) {
    let transcript = row["transcript"].as_str().unwrap();
    assert_localized_prefix(&notice.transcript, transcript);
    let status = row["status"].as_str().unwrap();
    if status.contains('{') {
        assert_localized_prefix(&notice.status, status);
    } else {
        assert_eq!(notice.status, localized(status));
    }
    assert_eq!(notice.show_route, row["showRoute"].as_bool().unwrap());
    assert!(
        !notice.transcript.contains(['{', '}']),
        "{}",
        notice.transcript
    );
    if transcript.contains("{modelAction}") {
        match selector {
            Some(control) => assert!(notice.transcript.contains(control), "{}", notice.transcript),
            None => assert!(notice.transcript.contains(localized("choose a model"))),
        }
    }
    if transcript.contains("{keyLocation}") {
        let location =
            selector.map_or_else(|| localized("the provider configuration"), |_| "`/keys`");
        assert!(notice.transcript.contains(location));
    }
    if transcript.contains("{restartAction}") {
        let action = if selector.is_some() {
            "Run `/restart-harn`"
        } else {
            "Restart the agent runtime"
        };
        assert!(notice.transcript.contains(localized(action)));
    }
}

fn registry_notices() {
    let registry: Value = serde_json::from_str(include_str!(
        "../../../../../../../spec/turn-stop-notices.json"
    ))
    .unwrap();
    let classes = registry["terminalClasses"].as_object().unwrap();
    assert!(!classes.is_empty());
    for selector in [None, Some("/model"), Some("--model")] {
        for (name, row) in classes {
            let class: HarnAgentTerminalClass = serde_json::from_value(json!(name)).unwrap();
            assert_notice(row, turn_stop_notice(&class, selector, None), selector);
        }
        let unknown: HarnAgentTerminalClass =
            serde_json::from_value(json!("future_class")).unwrap();
        assert_notice(
            &registry["fallback"],
            turn_stop_notice(&unknown, selector, None),
            selector,
        );
        assert_notice(
            &registry["runtimeExit"],
            runtime_exit_notice(selector),
            selector,
        );
        assert_notice(
            &registry["connectionFailure"],
            connection_failure_notice(selector),
            selector,
        );
        assert_notice(
            &registry["keyRejected"],
            key_rejected_notice(None, selector),
            selector,
        );
    }
    for (surface, control) in [
        (PolicyStopSurface::Interactive, "/model"),
        (PolicyStopSurface::Headless, "--model"),
    ] {
        for cause in [
            InferenceRefusalCause::PrivacyBoundary,
            InferenceRefusalCause::DataPosture,
        ] {
            let message =
                inference_route_refusal_summary(Some("provider/raw_model-id"), surface, cause);
            assert!(message.contains("`provider/raw_model-id`"));
            assert!(message.contains(control));
        }
    }
    assert!(policy_stop_remedy(true, PolicyStopSurface::Interactive).contains("/trust"));
    assert!(policy_stop_remedy(true, PolicyStopSurface::Headless).contains("--trust-workspace"));
    assert!(policy_stop_remedy(false, PolicyStopSurface::Headless)
        .contains("burin headless permissions list"));
}

fn shared_evidence() {
    let wall = "The agent ran past the overall time limit for this turn before finishing.";
    let reached = StopEvidence {
        model_reach: ModelReach::Reached,
        ..Default::default()
    };
    assert_eq!(
        incomplete_reason_summary("wall_clock_timeout", &reached),
        localized(wall)
    );
    if locale() == Locale::Ru {
        assert_eq!(
            incomplete_reason_summary("wall_clock_timeout", &reached),
            "Агент не успел завершить ход за отведённое общее время."
        );
    }
    let never_called = StopEvidence {
        model_reach: ModelReach::NotReached,
        ..Default::default()
    };
    for reason in ["wall_clock_timeout", "inactivity_timeout"] {
        assert_ne!(
            incomplete_reason_summary(reason, &never_called),
            incomplete_reason_summary(reason, &reached)
        );
        assert_ne!(
            incomplete_reason_summary(reason, &never_called),
            incomplete_reason_summary(reason, &StopEvidence::default())
        );
    }
    let stop = TerminalStop::from_checkpoint(&json!({
        "kind": "provider_error", "terminalClass": "provider_unavailable",
        "reason": "raw_reason", "message": "HTTP 503 raw_request_id", "detail": "raw_detail"
    }))
    .unwrap();
    assert_eq!(stop.machine_reason(), "agent_terminal_provider_error [provider_unavailable]: HTTP 503 raw_request_id (raw_detail)");
    for count in [1, 2, 5, 21] {
        let work = WorkDone {
            changed_paths: (0..count)
                .map(|index| format!("raw_file_{index}.rs"))
                .collect(),
            last_test_passed: Some(false),
            ..Default::default()
        }
        .sentence()
        .unwrap();
        assert!(work.contains("raw_file_0.rs"));
        assert!(work.contains(localized(" The last test run failed.")));
        let abandoned = StopEvidence {
            abandonment: Some(AbandonmentEvidence {
                cause: AbandonmentCause::NoToolCallSucceeded,
                attempted: count,
                succeeded: 0,
            }),
            ..Default::default()
        };
        let message = incomplete_reason_summary("agent_terminal_completion_unverified", &abandoned);
        assert!(!message.contains(['{', '}']));
        if count != 1 {
            assert!(message.contains(&count.to_string()));
        }
    }
}

fn requests(count: usize) -> Vec<HostRequestRecord> {
    (0..count)
        .map(|_| HostRequestRecord {
            operation: "host/call:raw_operation".to_string(),
            trace: None,
            permission: None,
        })
        .collect()
}

fn headless_envelopes() {
    let wall =
        localized("The agent ran past the overall time limit for this turn before finishing.");
    for count in [0, 1, 2, 5, 21] {
        let turn = AgentTurn {
            incomplete_reason: Some("wall_clock_timeout".to_string()),
            llm_call_count: 1,
            host_requests: requests(count),
            ..Default::default()
        };
        let outcome = agent_turn_outcome(&turn);
        assert_eq!(outcome.kind, Some("agent_timeout"));
        let message = outcome.error.as_ref().unwrap();
        assert!(message.starts_with(wall), "{message}");
        assert!(message.contains("wall_clock_timeout"));
        if count > 0 {
            assert!(message.contains("host_requests"));
        }
        let mut value = agent_turn_to_value(&turn, "task");
        attach_agent_turn_outcome(&outcome, &mut value);
        assert_eq!(value["error"], *message);
        assert_eq!(value["completed"], false);
        assert_eq!(value["outcome_kind"], "agent_timeout");
        assert_eq!(value["incomplete_reason"], "wall_clock_timeout");
        assert_eq!(value["host_requests"].as_array().unwrap().len(), count);
        if count > 0 {
            assert_eq!(
                value["host_requests"][0]["operation"],
                "host/call:raw_operation"
            );
        }
        let no_response = agent_turn_outcome(&AgentTurn {
            completed: true,
            host_requests: requests(count),
            ..Default::default()
        });
        assert_eq!(no_response.kind, Some("no_response"));
        let message = no_response.error.unwrap();
        assert_localized_prefix(message.strip_prefix("[no-response] ").unwrap(),
            "agent completed without a final assistant response. {host_requests}. Rerun with HARN_LLM_TRANSCRIPT_DIR=<dir> to inspect provider calls.");
        let missing_tool = agent_turn_outcome_with_requirements(
            &AgentTurn {
                completed: true,
                assistant_text: "response".to_string(),
                llm_call_count: 1,
                host_requests: requests(count),
                ..Default::default()
            },
            AgentTurnOutcomeRequirements {
                require_tool_call_events: true,
                ..Default::default()
            },
        );
        assert_eq!(missing_tool.kind, Some("tool_path_not_exercised"));
        assert_localized_prefix(&missing_tool.error.unwrap(),
            "agent turn completed after an LLM/mock attempt but produced zero tool_call_events (llm_calls: {llm_calls}, iteration_attempts: {iterations}, llm_call_attempts: {attempts}). {host_requests}.");
    }
    {
        let key = "agent turn ended, but its completion checks did not establish a result.";
        let gate_reason = "missing_visible_reply";
        let receipt = json!({
            "schema": "burin.completion_receipt.v1", "gate_passed": false, "gate_reason": gate_reason,
            "stop_decision": {"accepted": false},
            "product_session": {
                "saw_write": false,
                "any_verification_ran": false,
                "declared_verify_command": ""
            }
        });
        let outcome = agent_turn_outcome(&AgentTurn {
            completed: true,
            assistant_text: "response".to_string(),
            completion_receipt: Some(receipt),
            ..Default::default()
        });
        assert_eq!(outcome.kind, Some("agent_incomplete"));
        assert_eq!(outcome.error.as_deref(), Some(localized(key)));
    }
}

fn budget_certainty() {
    for kind in ["llm_cost_usd", "total_budget_usd"] {
        let mut messages = Vec::new();
        for spent in [None, Some(0.0), Some(0.0213)] {
            let turn = AgentTurn {
                budget_exhausted: Some(BudgetExhaustedStatus {
                    kind: Some(kind.to_string()),
                    session_cost_usd: spent,
                    ..Default::default()
                }),
                spend_ceiling: Some(json!({ "max_cost_usd": 0.02, "source": "--max-spend-usd" })),
                terminal_outcome: Some(
                    json!({"kind": "budget_exhausted", "message": "raw_projection_refusal"}),
                ),
                ..Default::default()
            };
            let outcome = agent_turn_outcome(&turn);
            assert_eq!(outcome.kind, Some("budget_exhausted"));
            let message = outcome.error.unwrap();
            assert_localized_prefix(&message,
                "Stopped at the spend cap: the run spent {spent} against the ${cap:.4} cap set by {setting}.{detail} Raise that setting to let a run spend more. {host_requests}.");
            assert!(message.contains("$0.0200"));
            assert!(message.contains("--max-spend-usd"));
            assert!(message.contains("raw_projection_refusal"));
            match spent {
                None => {
                    assert!(message.contains(localized("an unreported amount")));
                    assert!(!message.contains("$0.0000"));
                }
                Some(value) => assert!(message.contains(&format!("${value:.4}"))),
            }
            messages.push(message);
        }
        assert_ne!(messages[0], messages[1]);
        assert_ne!(messages[1], messages[2]);
    }
    let stepped = agent_turn_outcome(&AgentTurn {
        budget_exhausted: Some(BudgetExhaustedStatus {
            kind: Some("max_iterations".to_string()),
            ..Default::default()
        }),
        completion_receipt: Some(json!({"failed_check": "npm test"})),
        ..Default::default()
    })
    .error
    .unwrap();
    assert_localized_prefix(&stepped, "Stopped at the step limit.");
    assert!(
        stepped.contains(&localized(" `{command}` still fails.").replace("{command}", "npm test"))
    );
    let outcome = agent_turn_outcome(&AgentTurn {
        budget_exhausted: Some(BudgetExhaustedStatus {
            kind: Some("raw_budget_kind".to_string()),
            ..Default::default()
        }),
        host_requests: requests(2),
        ..Default::default()
    });
    assert_eq!(outcome.kind, Some("budget_exhausted"));
    let message = outcome.error.unwrap();
    assert_localized_prefix(
        &message,
        "agent turn hit a hard budget ceiling (kind: {kind}, spend: {cost}). {host_requests}.",
    );
    assert!(message.contains("raw_budget_kind"));
    assert!(message.contains(translate("unknown")));
    assert!(message.contains("host_requests"));
}
