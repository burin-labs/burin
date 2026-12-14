//! Persisted projections of a settled headless outcome.

use super::*;
use crate::subcommands::engine::outcome::{agent_turn_outcome, attach_agent_turn_outcome};
use crate::subcommands::engine::testing::resolved_fixture;
use burin_tui_util::conversation_store::{
    persist_interactive_session_open, InteractiveConversationSeed, AGENT_TURN_EVENT_TYPE,
};
use harn_session_store::{AppendEvent, ReadRange, SessionEventKind, SessionStore};
use serde_json::{json, Value};

fn budget_cut_turn(root: &Path, session_id: &str, verified: bool) -> AgentTurn {
    let terminal = json!({
        "kind": "policy_budget",
        "reason": "max_iterations",
        "owner": "policy",
    });
    AgentTurn {
        session_id: session_id.to_string(),
        session_projection: Some(
            burin_tui_engine::SessionRunRecordProjection::for_test(root, &root.join(".harn"))
                .expect("test session scope"),
        ),
        completed: false,
        assistant_text: "The work landed before the iteration limit.".to_string(),
        incomplete_reason: Some("budget_exhausted_max_iterations".to_string()),
        budget_exhausted: Some(crate::engine_driver::BudgetExhaustedStatus {
            kind: Some("max_iterations".to_string()),
            ..Default::default()
        }),
        terminal_outcome: Some(terminal.clone()),
        completion_receipt: Some(json!({
            "stop_decision": {"accepted": true},
            "gate_passed": verified,
            "gate_reason": if verified { "verified_after_write" } else { "missing_verification" },
            "product_session": {
                "any_verification_ran": verified,
                "saw_write": true,
            },
            "terminal": terminal,
        })),
        ..Default::default()
    }
}

fn projected_budget_cut(turn: &AgentTurn) -> Value {
    let outcome = agent_turn_outcome(turn);
    let mut value = agent_turn_to_value(turn, "task");
    attach_agent_turn_outcome(&outcome, &mut value);
    value
}

#[test]
fn final_cost_preserves_canonical_known_free_and_unknown_prices() {
    for (cost, known, child, child_unpriced) in [
        (Some(0.25), 0.25, false, false),
        (Some(0.0), 0.0, false, false),
        (None, 0.125, false, false),
        (Some(0.25), 0.25, true, false),
        (Some(0.25), 0.25, true, true),
    ] {
        let root = tempfile::tempdir().unwrap();
        let project = root.path().to_string_lossy();
        let session_id = "priced-session";
        let artifacts = persist_interactive_session_open(
            &project,
            &InteractiveConversationSeed {
                session_id,
                parent_session_id: None,
                title: None,
                provider: "openai",
                model: "gpt-5.6-luna",
                source: "test",
            },
        )
        .unwrap();
        let store =
            burin_tui_util::session_catalog::open_canonical_store(&artifacts.store_path).unwrap();
        futures::executor::block_on(store.update(
            session_id,
            harn_session_store::UpdateSession {
                usage_input: Some(1234),
                usage_cost_usd_micros: Some(2_000_000),
                ..Default::default()
            },
        ))
        .unwrap();
        futures::executor::block_on(store.append(
            session_id,
            AppendEvent::new(
                SessionEventKind::Custom {
                    custom_type: "llm_call".into(),
                },
                json!({"transcript_event": {
                    "kind": "llm_call", "role": "assistant", "text": "",
                    "metadata": {
                        "provider": "openai", "model": "gpt-5.6-luna",
                        "input_tokens": 10, "output_tokens": 1,
                        "cost_usd": cost, "known_cost_usd": known,
                        "unpriced_calls": u32::from(cost.is_none()),
                        "usage_unknown_calls": 0,
                    }
                }}),
            ),
        ))
        .unwrap();
        let mut turn = budget_cut_turn(root.path(), session_id, false);
        turn.usage_totals.cost_usd = 0.01;
        if child {
            let mut accumulator = burin_tui_session_core::TurnAccumulator::default();
            accumulator.apply(
                burin_tui_protocol::RenderEvent::Notification {
                    method: burin_tui_protocol::method::HARN_AGENT_EVENT.into(),
                    params: json!({
                        "sessionId": "sub_agent_session_child", "kind": "iteration_end",
                        "iterationInfo": {"model": "gpt-5.6-luna", "run_usage": {
                            "provider_call_count": 1, "input_tokens": 10, "output_tokens": 1,
                            "cost_usd": if child_unpriced { None } else { Some(0.5) },
                            "known_cost_usd": 0.5,
                            "unpriced_calls": u32::from(child_unpriced),
                            "cache_read_tokens": 0, "cache_write_tokens": 0,
                        }}
                    }),
                },
                None,
            );
            turn.delegated_usage = accumulator.delegated_usage;
        }
        let mut value = projected_budget_cut(&turn);
        attach_observability_artifacts(&project, "task", &turn, &resolved_fixture(), &mut value)
            .unwrap();
        assert_eq!(value["usage"]["known_cost_usd"], 0.01);
        let child_cost = if child { 0.5 } else { 0.0 };
        assert_eq!(value["usage"]["total_known_cost_usd"], known + child_cost);
        assert_eq!(
            value["usage"]["total_cost_usd"],
            json!(cost
                .filter(|_| !child_unpriced)
                .map(|cost| cost + child_cost))
        );
        assert_eq!(
            value["usage"]["total_cost_coverage"],
            if child {
                "latest_run_record_and_delegated_iteration_events"
            } else {
                "latest_run_record"
            }
        );
        let saved = futures::executor::block_on(store.describe(session_id)).unwrap();
        assert_eq!(saved.usage_cost_usd_micros, 2_000_000);
        assert_eq!(saved.usage_input, 1234);
    }
}

#[test]
fn queued_physical_spend_keeps_prior_runs_and_separates_child_usage() {
    for (unpriced, unknown_tokens) in [(false, Some(0u64)), (true, Some(0)), (false, Some(1))] {
        let root = tempfile::tempdir().unwrap();
        let project = root.path().to_string_lossy();
        let session_id = "queued-session";
        let artifacts = persist_interactive_session_open(
            &project,
            &InteractiveConversationSeed {
                session_id,
                parent_session_id: None,
                title: None,
                provider: "openai",
                model: "gpt-5.6-luna",
                source: "test",
            },
        )
        .unwrap();
        let store =
            burin_tui_util::session_catalog::open_canonical_store(&artifacts.store_path).unwrap();
        futures::executor::block_on(store.update(
            session_id,
            harn_session_store::UpdateSession {
                usage_input: Some(10),
                usage_cost_usd_micros: Some(250_000),
                ..Default::default()
            },
        ))
        .unwrap();
        let mut acc = burin_tui_session_core::TurnAccumulator::default();
        for (run, session, parent, cost, known, unknown) in [
            ("first", "loop-parent", "", Some(0.25), 0.25, Some(0)),
            (
                "second",
                "loop-parent",
                "",
                (!unpriced).then_some(0.5),
                0.5,
                unknown_tokens,
            ),
            (
                "child",
                "sub_agent_session_child",
                "loop-parent",
                Some(0.125),
                0.125,
                Some(0),
            ),
        ] {
            acc.apply(
                burin_tui_protocol::RenderEvent::Notification {
                    method: burin_tui_protocol::method::HARN_AGENT_EVENT.into(),
                    params: json!({
                        "sessionId": session, "kind": "provider_usage",
                        "run_usage": {
                            "run_id": run, "parent_session_id": parent, "lineage_known": true,
                            "provider_call_count": 1, "input_tokens": 10, "output_tokens": 2,
                            "cache_read_tokens": 0, "cache_write_tokens": 0,
                            "cost_usd": cost, "known_cost_usd": known,
                            "unpriced_calls": u64::from(cost.is_none()),
                            "usage_unknown_calls": unknown,
                        }
                    }),
                },
                None,
            );
            if run == "first" {
                acc.begin_next_run();
            }
        }
        acc.apply(
            burin_tui_protocol::RenderEvent::Notification {
                method: burin_tui_protocol::method::HARN_AGENT_EVENT.into(),
                params: json!({
                    "sessionId": "sub_agent_session_child", "kind": "iteration_end",
                    "iterationInfo": {"model":"gpt-5.6-luna", "run_usage": {
                        "provider_call_count":1, "input_tokens":10, "output_tokens":2,
                        "cost_usd":0.125, "known_cost_usd":0.125, "unpriced_calls":0,
                        "usage_unknown_calls":0, "cache_read_tokens":0, "cache_write_tokens":0
                    }}
                }),
            },
            None,
        );
        // The durable run report contains only the last invocation.
        futures::executor::block_on(store.append(
            session_id,
            AppendEvent::new(
                SessionEventKind::Custom {
                    custom_type: "llm_call".into(),
                },
                json!({"transcript_event": {"kind":"llm_call", "metadata": {
                    "input_tokens":10, "output_tokens":2, "cost_usd":0.5,
                    "known_cost_usd":0.5, "unpriced_calls":0, "usage_unknown_calls":0
                }}}),
            ),
        ))
        .unwrap();
        let mut turn = budget_cut_turn(root.path(), session_id, false);
        turn.physical_usage = acc.live_usage_snapshot();
        turn.direct_physical_usage = acc.live_direct_usage_snapshot();
        turn.delegated_usage = acc.delegated_usage;
        let mut value = projected_budget_cut(&turn);
        attach_observability_artifacts(&project, "task", &turn, &resolved_fixture(), &mut value)
            .unwrap();
        assert_eq!(value["usage"]["total_known_cost_usd"], 0.875);
        assert_eq!(
            value["usage"]["total_cost_usd"],
            json!((!unpriced).then_some(0.875))
        );
        assert_eq!(value["usage"]["total_provider_calls"], 3);
        assert_eq!(
            value["usage"]["total_cost_coverage"],
            "live_provider_ledger"
        );
        let saved = futures::executor::block_on(store.describe(session_id)).unwrap();
        assert_eq!(
            saved.usage_cost_usd_micros,
            if unpriced { 250_000 } else { 750_000 }
        );
        assert_eq!(
            saved.usage_input,
            if unknown_tokens == Some(0) { 20 } else { 10 }
        );
    }
}

#[test]
fn persisted_budget_cut_uses_the_shared_outcome_projection() {
    for (verified, expected_end_reason, expected_completed, expected_error) in [
        (true, "completed_then_cut", true, false),
        (false, "unverified", false, true),
    ] {
        let root = tempfile::tempdir().expect("tempdir");
        let project = root.path().to_string_lossy().into_owned();
        let session_id = if verified {
            "verified-budget-cut"
        } else {
            "unverified-budget-cut"
        };
        let turn = budget_cut_turn(root.path(), session_id, verified);
        let mut value = projected_budget_cut(&turn);
        assert_eq!(value["completed"], expected_completed);
        assert_eq!(value["end_reason"], expected_end_reason);
        assert_eq!(
            value.get("error").and_then(Value::as_str).is_some(),
            expected_error
        );

        attach_observability_artifacts(&project, "task", &turn, &resolved_fixture(), &mut value)
            .expect("persist projected headless outcome");

        let store = burin_tui_util::session_catalog::open_canonical_store(
            burin_tui_util::session_catalog::canonical_session_store_path(&project),
        )
        .expect("open canonical session store");
        let events = futures::executor::block_on(store.read(session_id, ReadRange::default()))
            .expect("read canonical session events")
            .events;
        let run_terminal = events
            .iter()
            .find(|event| event.kind.discriminator() == "agent_run_terminal")
            .expect("persisted run terminal");
        let metadata = &run_terminal.payload["transcript_event"]["metadata"];
        assert_eq!(
            metadata["final_status"],
            if verified { "completed" } else { "failed" }
        );
        assert_eq!(metadata["end_reason"], expected_end_reason);
        assert_eq!(metadata["terminal"]["kind"], "policy_budget");
        assert_eq!(metadata["terminal"]["owner"], "policy");
        assert_eq!(metadata["terminal"]["reason"], "max_iterations");
        let turn_event = events
            .iter()
            .find(|event| {
                event.kind
                    == (SessionEventKind::Custom {
                        custom_type: AGENT_TURN_EVENT_TYPE.to_string(),
                    })
            })
            .expect("persisted agent turn facts");
        assert_eq!(turn_event.payload["end_reason"], expected_end_reason);
        assert_eq!(
            turn_event.payload["incomplete_reason"],
            if verified {
                Value::Null
            } else {
                json!("budget_exhausted_max_iterations")
            }
        );
        assert_eq!(turn_event.payload["outcome_kind"], "budget_exhausted");
        assert_eq!(
            turn_event.payload["error"].as_str().is_some(),
            expected_error
        );
    }
}

#[test]
fn projected_outcome_does_not_replace_harn_owned_terminal() {
    let root = tempfile::tempdir().expect("tempdir");
    let project = root
        .path()
        .canonicalize()
        .unwrap()
        .to_string_lossy()
        .into_owned();
    let session_id = "harn-owned-budget-terminal";
    let artifacts = persist_interactive_session_open(
        &project,
        &InteractiveConversationSeed {
            session_id,
            parent_session_id: None,
            title: None,
            provider: "openai",
            model: "gpt-5.6-luna",
            source: "test",
        },
    )
    .expect("seed Harn-owned session");
    let store = burin_tui_util::session_catalog::open_canonical_store(&artifacts.store_path)
        .expect("open canonical session store");
    futures::executor::block_on(store.append(
        session_id,
        AppendEvent::new(
            SessionEventKind::Custom {
                custom_type: "agent_run_terminal".to_string(),
            },
            json!({
                "transcript_event": {
                    "kind": "agent_run_terminal",
                    "role": "system",
                    "visibility": "internal",
                    "text": "",
                    "metadata": {
                        "final_status": "budget_exhausted",
                        "stop_reason": "max_iterations",
                        "terminal": {
                            "kind": "policy_budget",
                            "owner": "policy",
                            "reason": "max_iterations",
                        },
                    },
                },
            }),
        ),
    ))
    .expect("append Harn-owned terminal");

    let turn = budget_cut_turn(root.path(), session_id, true);
    let mut value = projected_budget_cut(&turn);
    attach_observability_artifacts(&project, "task", &turn, &resolved_fixture(), &mut value)
        .expect("persist projected outcome alongside Harn terminal");

    let events = futures::executor::block_on(store.read(session_id, ReadRange::default()))
        .expect("read canonical session events")
        .events;
    let terminals: Vec<_> = events
        .iter()
        .filter(|event| event.kind.discriminator() == "agent_run_terminal")
        .collect();
    assert_eq!(
        terminals.len(),
        1,
        "Burin must not duplicate Harn's terminal"
    );
    let metadata = &terminals[0].payload["transcript_event"]["metadata"];
    assert_eq!(metadata["final_status"], "budget_exhausted");
    assert_eq!(metadata["terminal"]["kind"], "policy_budget");
    assert_eq!(metadata["terminal"]["owner"], "policy");
    assert_eq!(metadata["terminal"]["reason"], "max_iterations");
    assert_eq!(
        events
            .iter()
            .find(|event| {
                event.kind
                    == (SessionEventKind::Custom {
                        custom_type: AGENT_TURN_EVENT_TYPE.to_string(),
                    })
            })
            .expect("projected agent turn")
            .payload["end_reason"],
        "completed_then_cut"
    );
}
