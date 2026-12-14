//! Interactive per-turn reduction now delegates to the shared
//! [`burin_tui_session_core::TurnAccumulator`] (burin#3754 PR4). These tests pin
//! the peeled quantities — usage running-totals + session-total adoption, the
//! budget-exhausted stop, the dual-id tool ledger, escalation surfacing, grouped
//! assistant text — AND assert parity with the accumulator the headless surface
//! reads, so the peel is proven behaviour-preserving rather than hoped.

use super::*;
use burin_tui_engine::{ChannelTransport, RenderEvent};
use burin_tui_session_core::{Reduction, TurnAccumulator};
use burin_tui_state::{AgentStatus, MessageRole, ToolStatus};
use serde_json::{json, Value};
use std::time::{Duration, Instant};

fn tool_call(id: &str, name: &str) -> RenderEvent {
    RenderEvent::ToolCall {
        session_id: "s1".into(),
        tool_call_id: id.into(),
        tool_name: name.into(),
        raw_input: None,
    }
}

fn tool_update(id: &str, name: Option<&str>, status: &str) -> RenderEvent {
    RenderEvent::ToolCallUpdate {
        session_id: "s1".into(),
        tool_call_id: id.into(),
        tool_name: name.map(str::to_string),
        status: status.into(),
        raw_input: None,
        raw_output: None,
        error_category: None,
        mutation_status: None,
    }
}

fn pipeline_log() -> RenderEvent {
    RenderEvent::PipelineLog {
        session_id: "s1".into(),
        level: "warn".into(),
        message: "degraded safely".into(),
        fields: Some(json!({"component": "context"})),
    }
}

fn iteration_start() -> RenderEvent {
    agent_event("iteration_start", json!({ "iteration": 0 }))
}

fn iteration_end(
    calls: u64,
    cost_usd: f64,
    input: u64,
    output: u64,
    cread: u64,
    cwrite: u64,
) -> RenderEvent {
    agent_event(
        "iteration_end",
        json!({ "iterationInfo": {
            "provider": "openrouter",
            "model": "qwen",
            "serving_base_url": "https://openrouter.ai/api/v1",
            "cache_supported": false,
            "run_usage": run_usage(calls, cost_usd, input, output, cread, cwrite),
        } }),
    )
}

/// Harn's cumulative provider ledger for the run after `calls` calls.
fn run_usage(
    calls: u64,
    cost_usd: f64,
    input: u64,
    output: u64,
    cread: u64,
    cwrite: u64,
) -> serde_json::Value {
    json!({
        "provider_call_count": calls,
        "input_tokens": input,
        "output_tokens": output,
        "cache_read_tokens": cread,
        "cache_write_tokens": cwrite,
        "cost_usd": cost_usd,
        "known_cost_usd": cost_usd,
    })
}

/// Put the app in a running turn rooted at a throwaway project dir so the usage
/// store writes land in a temp path instead of the cwd.
fn running_app(dir: &std::path::Path) -> App {
    let mut app = App::new();
    app.project_root = dir.to_string_lossy().into_owned();
    app.session_id = Some("s1".to_string());
    app.active_prompt_id = Some(7);
    // Match `submit_prompt_blocks`: baseline session-cumulative call counts
    // before the per-turn accumulator starts counting this turn's events.
    app.runtime.begin_turn_usage();
    app.runtime.mark_running(None);
    app
}

/// A frame that names no provider or model is attributed to the session's own
/// selection, and an `HARN_LLM_*` pair naming a different model does not move
/// it.
///
/// The environment here names the wrong model on purpose: if the fallback
/// still read it, both assertions below would name `wrong-provider`.
#[test]
fn a_frame_without_a_model_is_attributed_to_the_session_selection() {
    let guard = EnvGuard::new(&["HARN_LLM_PROVIDER", "HARN_LLM_MODEL"]);
    guard.set("HARN_LLM_PROVIDER", "wrong-provider");
    guard.set("HARN_LLM_MODEL", "wrong-model");
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = running_app(dir.path());
    app.host_session_controls.set_selected_model(
        "openrouter",
        "qwen/qwen3.6-flash",
        None::<i64>,
        None,
    );

    apply_render_event(
        &mut app,
        &agent_event(
            "iteration_end",
            json!({ "iterationInfo": {
                "run_usage": run_usage(1, 0.25, 1200, 300, 0, 0),
            } }),
        ),
    );

    let records = burin_tui_util::usage_store::read_records(
        burin_tui_util::usage_store::project_usage_store_path(&app.project_root),
    )
    .expect("usage records");
    let record = records.last().expect("one usage record");
    assert_eq!(record.provider, "openrouter");
    assert_eq!(record.model, "qwen/qwen3.6-flash");
}

/// With no selection published either, the record says so rather than
/// borrowing whatever the environment happens to hold.
#[test]
fn a_frame_without_a_model_and_no_selection_records_unknown() {
    let guard = EnvGuard::new(&["HARN_LLM_PROVIDER", "HARN_LLM_MODEL"]);
    guard.set("HARN_LLM_PROVIDER", "wrong-provider");
    guard.set("HARN_LLM_MODEL", "wrong-model");
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = running_app(dir.path());

    apply_render_event(
        &mut app,
        &agent_event(
            "iteration_end",
            json!({ "iterationInfo": {
                "run_usage": run_usage(1, 0.25, 1200, 300, 0, 0),
            } }),
        ),
    );

    let records = burin_tui_util::usage_store::read_records(
        burin_tui_util::usage_store::project_usage_store_path(&app.project_root),
    )
    .expect("usage records");
    let record = records.last().expect("one usage record");
    assert_eq!(record.provider, "unknown");
    assert_eq!(record.model, "unknown");
}

#[test]
fn multi_iteration_turn_normalizes_per_call_usage_from_accumulator() {
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = running_app(dir.path());

    // Harn reports the run's cumulative ledger on every iteration_end.
    apply_render_event(&mut app, &iteration_end(1, 0.25, 1200, 300, 40, 10));
    apply_render_event(&mut app, &iteration_end(2, 0.40, 3200, 800, 95, 28));

    // The shared reducer adopts the ledger; it sums nothing itself.
    assert!((app.runtime.total_cost_usd() - 0.40).abs() < 1e-9);
    assert_eq!(app.runtime.total_tokens(), 4000);
    assert_eq!(app.runtime.usage().cache_read_tokens, 95);
    assert_eq!(app.runtime.usage().cache_write_tokens, 28);
    // burin#5343: completed LLM iterations must advance the session rollup, not
    // stay frozen at 0 after token adoption alone.
    assert_eq!(app.runtime.usage().llm_calls, 2);

    // The shared accumulator was fed every event and holds the same reduction.
    assert_eq!(app.turn_acc.llm_call_count, 2);
    assert_eq!(app.turn_acc.usage_totals.input_tokens, 3200);
    assert_eq!(app.turn_acc.usage_totals.output_tokens, 800);
    assert!((app.turn_acc.usage_totals.cost_usd - 0.40).abs() < 1e-9);

    // The usage store records the second provider call exactly once.
    let usage_path = burin_tui_util::usage_store::project_usage_store_path(&app.project_root);
    let records = burin_tui_util::usage_store::read_records(usage_path).expect("usage records");
    assert_eq!(records.len(), 2);
    assert_eq!(records[1].schema_version, 3);
    assert_eq!(
        records[1].serving_base_url.as_deref(),
        Some("https://openrouter.ai/api/v1")
    );
    assert_eq!(records[1].cache_supported, Some(false));
    assert_eq!(records[1].input_tokens, Some(2000));
    assert_eq!(records[1].output_tokens, Some(500));
    assert_eq!(records[1].cache_read_tokens, Some(55));
    assert_eq!(records[1].cache_write_tokens, Some(18));
    assert!((records[1].known_cost_usd - 0.15).abs() < 1e-9);
    assert_eq!(records[1].cost_usd, None);
}

#[test]
fn provider_retry_checkpoint_updates_interactive_attempt_accounting() {
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = running_app(dir.path());

    apply_render_event(&mut app, &iteration_start());
    apply_render_event(
        &mut app,
        &agent_event(
            "typed_checkpoint",
            json!({
                "checkpoint": {
                    "schema": "burin.llm_provider_attempts.v1",
                    "provider_attempts": {
                        "total": 2,
                        "rate_limited": 1,
                        "empty_completion": 0,
                        "other": 0
                    }
                }
            }),
        ),
    );
    apply_render_event(&mut app, &iteration_end(1, 0.01, 100, 20, 0, 0));

    assert_eq!(app.runtime.usage().llm_calls, 1);
    assert_eq!(app.runtime.llm_call_attempts(), 2);
    assert_eq!(app.turn_acc.provider_attempts().unwrap().rate_limited, 1);
    assert_eq!(app.turn_acc.usage_checkpoints[0].llm_call_attempts, 2);
}

#[test]
fn failed_provider_call_updates_interactive_attempts_before_iteration_end() {
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = running_app(dir.path());

    apply_render_event(&mut app, &iteration_start());
    assert_eq!(app.runtime.llm_call_attempts(), 0);
    apply_render_event(
        &mut app,
        &agent_event(
            "llm_call_log",
            json!({
                "provider": "fireworks",
                "model": "gpt-oss-120b",
                "status": "invalid_request",
                "iteration": 0,
                "attempt": 1,
            }),
        ),
    );

    assert_eq!(app.turn_acc.provider_call_attempts.len(), 1);
    assert_eq!(app.runtime.usage().llm_calls, 0);
    assert_eq!(app.runtime.llm_call_attempts(), 1);
}

#[test]
fn sub_agent_iteration_end_does_not_inflate_the_hud() {
    // A nested sub-agent/dispatch child streams its own `iteration_end` on the
    // same global stream under a `sub_agent_session_` namespace. The accumulator
    // filters it, so sourcing HUD adoption from the accumulator no longer inflates
    // the parent's cost/token totals (headless has always filtered this).
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = running_app(dir.path());

    let child = RenderEvent::Notification {
        method: burin_tui_protocol::method::HARN_AGENT_EVENT.to_string(),
        params: json!({
            "sessionId": "sub_agent_session_child",
            "kind": "iteration_end",
            "iterationInfo": { "cost_usd": 9.9, "input_tokens": 9999, "output_tokens": 9999 },
        }),
    };
    apply_render_event(&mut app, &child);

    assert_eq!(app.runtime.total_cost_usd(), 0.0);
    assert_eq!(app.runtime.total_tokens(), 0);
    assert_eq!(app.runtime.usage().llm_calls, 0);
    assert_eq!(app.turn_acc.usage_totals.input_tokens, 0);
    assert_eq!(app.turn_acc.llm_call_count, 0);
}

#[test]
fn top_level_budget_exhausted_parks_stop_card_via_reduction() {
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = running_app(dir.path());
    app.runtime.set_spend_limits(burin_tui_state::SpendLimits {
        max_cost_usd: Some(1.0),
        max_tokens: None,
    });

    apply_render_event(
        &mut app,
        &agent_event(
            "budget_exhausted",
            json!({ "budgetKind": "llm_cost_usd", "costUsd": 1.05 }),
        ),
    );

    let card = app.approval.as_ref().expect("stop card parked");
    assert!(card.request.action_summary.contains("$1.05"), "final spend");
    assert_eq!(card.wire_id, Value::Null);
    assert_eq!(app.runtime.status(), AgentStatus::AwaitingApproval);
}

#[test]
fn sub_agent_budget_exhausted_does_not_park_stop_card() {
    // The accumulator's `Reduction::BudgetExhausted` is only surfaced for the
    // top-level agent, so a contained child exhaustion no longer aborts the
    // parent turn with a spend-limit modal.
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = running_app(dir.path());

    let finished = apply_render_event(
        &mut app,
        &RenderEvent::Notification {
            method: burin_tui_protocol::method::HARN_AGENT_EVENT.to_string(),
            params: json!({
                "sessionId": "sub_agent_session_child",
                "kind": "budget_exhausted",
                "budgetKind": "llm_cost_usd",
                "costUsd": 1.05,
            }),
        },
    );

    assert!(!finished);
    assert!(
        app.approval.is_none(),
        "child exhaustion must not park a card"
    );
    assert_eq!(app.runtime.status(), AgentStatus::Running);
}

#[test]
fn dual_id_tool_call_lands_on_one_timeline_entry_and_ledger() {
    // burin#2244: the `tool-`-prefixed announcement and the bare-provider-id
    // execution are the SAME call. Both the interactive timeline and the shared
    // accumulator count it once.
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = running_app(dir.path());

    apply_render_event(&mut app, &tool_call("tool-call_a1b2", "edit"));
    apply_render_event(&mut app, &tool_update("call_a1b2", None, "completed"));
    apply_render_event(&mut app, &tool_call("call_ffee", "look"));

    assert_eq!(app.timeline.tool_calls().count(), 2, "one entry per call");
    assert_eq!(
        app.turn_acc.tool_calls,
        vec!["edit".to_string(), "look".to_string()]
    );
}

#[test]
fn escalation_receipt_surfaces_notice_and_is_captured_in_accumulator() {
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = running_app(dir.path());

    apply_render_event(
        &mut app,
        &agent_event(
            "typed_checkpoint",
            json!({
                "checkpoint": {
                    "schema": "burin.escalation_receipt.v1",
                    "seq": 1,
                    "verify_failures_before": 2,
                    "to_model": { "provider": "anthropic", "model": "claude-opus-4-8" },
                    "cost": { "actual_cost_usd": 0.04 }
                }
            }),
        ),
    );

    let notice = app.notice_text().expect("escalation notice");
    assert!(notice.contains("anthropic/claude-opus-4-8"), "{notice}");
    let receipt = app.turn_acc.escalation_receipt.as_ref().expect("captured");
    assert_eq!(receipt["seq"], json!(1));
}

#[test]
fn assistant_text_groups_per_iteration_in_the_accumulator() {
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = running_app(dir.path());

    apply_render_event(&mut app, &chunk("alpha"));
    apply_render_event(&mut app, &iteration_end(1, 0.01, 1, 1, 0, 0));
    apply_render_event(&mut app, &chunk("beta"));
    app.turn_acc.flush_assistant_message();

    assert_eq!(
        app.turn_acc.assistant_messages,
        vec!["alpha".to_string(), "beta".to_string()]
    );
    assert_eq!(app.turn_acc.assistant_text, "alphabeta");
}

#[test]
fn new_prompt_resets_the_turn_accumulator() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = App::new();
    app.project_root = dir.path().to_string_lossy().into_owned();
    app.session_id = Some("s1".to_string());

    // Populate the accumulator, then submit a fresh prompt.
    apply_render_event(&mut app, &tool_call("call_1", "look"));
    assert_eq!(app.turn_acc.tool_calls, vec!["look".to_string()]);
    app.submit_text(&transport, "next").expect("submit");

    assert!(app.turn_acc.tool_calls.is_empty(), "reset at turn start");
    assert_eq!(app.turn_acc.llm_call_count, 0);
    assert!(app.active_prompt_id.is_some());
}

#[test]
fn completed_turn_terminalizes_open_tool_chips() {
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = running_app(dir.path());
    apply_render_event(&mut app, &tool_call("call_open", "run"));
    assert!(!app
        .timeline
        .tool_call("call_open")
        .expect("tool call")
        .status
        .is_terminal());

    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(7),
            result: json!({}),
        },
    );

    let entry = app.timeline.tool_call("call_open").expect("tool call");
    assert!(entry.status.is_terminal());
    assert_eq!(
        entry.output_preview.as_deref(),
        Some("ended without terminal update")
    );
}

#[test]
fn completed_turn_keeps_a_tracked_background_command_running() {
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = running_app(dir.path());
    apply_render_event(&mut app, &tool_call("call_run", "run"));
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "call_run".into(),
            tool_name: Some("run".into()),
            status: "completed".into(),
            raw_input: None,
            raw_output: Some(json!({"text": "Command running in background. Handle: h1",
                "data": {"run_outcome": {"handle_id": "h1", "command_status": "running"}}})),
            error_category: None,
            mutation_status: None,
        },
    );
    let row_key = app.timeline.tool_call("call_run").unwrap().row_key;
    assert!(app.background_commands.any_running());
    assert_eq!(
        app.timeline.tool_call("call_run").unwrap().status,
        ToolStatus::Running
    );

    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(7),
            result: json!({}),
        },
    );

    let row = app
        .timeline
        .tool_call_by_row_key(row_key)
        .expect("original command row");
    assert_eq!(row.status, ToolStatus::Running);
    assert_eq!(row.output_preview.as_deref(), Some("running in background"));
    assert!(app.background_commands.any_running());

    let (transport, _req_rx) = ChannelTransport::for_test();
    app.submit_text(&transport, "next turn").expect("submit");
    let next_prompt_id = app.active_prompt_id.expect("active prompt");
    apply_render_event(&mut app, &tool_call("call_run", "look"));
    let next_row_key = app.timeline.tool_call("call_run").unwrap().row_key;
    assert_ne!(row_key, next_row_key, "reused ID must address a new row");
    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(next_prompt_id),
            result: json!({}),
        },
    );
    assert_eq!(
        app.timeline.tool_call_by_row_key(row_key).unwrap().status,
        ToolStatus::Running
    );
    assert_eq!(
        app.timeline
            .tool_call_by_row_key(next_row_key)
            .unwrap()
            .status,
        ToolStatus::Error,
        "an untracked call still needs a terminal update"
    );

    app.submit_text(&transport, "check the command")
        .expect("submit");
    apply_render_event(&mut app, &tool_call("call_wait", "wait_command"));
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "call_wait".into(),
            tool_name: Some("wait_command".into()),
            status: "completed".into(),
            raw_input: None,
            raw_output: Some(json!({"text": "Command succeeded (exit 0)",
                "data": {"run_outcome": {"handle_id": "h1", "command_status": "succeeded", "exit_code": 0}}})),
            error_category: None,
            mutation_status: None,
        },
    );
    assert_eq!(
        app.timeline.tool_call_by_row_key(row_key).unwrap().status,
        ToolStatus::Ok,
        "the original row settles when its handle reports an outcome"
    );
    assert!(!app.background_commands.any_running());
}

#[test]
fn interactive_fold_feeds_accumulator_in_lockstep_with_headless() {
    // Parity: the SAME event sequence, fed through the interactive
    // `apply_render_event`, leaves `app.turn_acc` in the same reduced state a
    // bare accumulator (what headless reads) reaches. This guards against the
    // interactive fold ever dropping an event type from the shared reduction.
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = running_app(dir.path());

    let sequence = vec![
        chunk("Working"),
        tool_call("tool-call_z", "run"),
        tool_update("call_z", None, "completed"),
        pipeline_log(),
        iteration_end(1, 0.02, 500, 120, 8, 3),
        chunk("Done"),
        iteration_end(2, 0.05, 1400, 360, 20, 8),
    ];

    let mut headless = TurnAccumulator::default();
    for event in &sequence {
        // Same events, no elapsed clock (TTFT is timing-derived and skipped).
        assert_eq!(headless.apply(event.clone(), None), Reduction::Absorbed);
        apply_render_event(&mut app, event);
    }

    // Every accumulated, timing-independent quantity matches.
    assert_eq!(app.turn_acc.tool_calls, headless.tool_calls);
    assert_eq!(app.turn_acc.tool_call_events, headless.tool_call_events);
    assert_eq!(app.turn_acc.pipeline_logs, headless.pipeline_logs);
    assert_eq!(
        app.turn_acc.pipeline_logs_dropped,
        headless.pipeline_logs_dropped
    );
    assert_eq!(app.turn_acc.usage_totals, headless.usage_totals);
    assert_eq!(app.turn_acc.llm_call_count, headless.llm_call_count);
    assert_eq!(app.turn_acc.iteration_attempts, headless.iteration_attempts);
    assert_eq!(app.turn_acc.stance_transitions, headless.stance_transitions);
    assert_eq!(app.turn_acc.skill_states, headless.skill_states);
    assert_eq!(app.turn_acc.assistant_text, headless.assistant_text);
    assert_eq!(app.turn_acc.escalation_receipt, headless.escalation_receipt);
}

#[test]
fn interactive_turn_persist_advances_canonical_usage() {
    // The live accumulator still owns immediate UI timing. Durable chronology
    // and timing are journaled by Harn; Burin only projects cumulative token
    // metadata into the canonical session row.
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = running_app(dir.path());
    app.runtime
        .set_running_started_at(Instant::now() - Duration::from_millis(250));
    app.timeline
        .append_message(MessageRole::User, "do the thing".to_string());
    apply_render_event(&mut app, &iteration_start());
    apply_render_event(&mut app, &iteration_end(1, 0.01, 100, 20, 0, 0));
    apply_render_event(&mut app, &chunk("done"));
    assert_eq!(app.runtime.usage().llm_calls, 1);
    assert_eq!(app.runtime.llm_call_attempts(), 1);

    super::super::events::finish_turn(&mut app, super::super::events::TurnOutcome::Completed);
    assert!(app.runtime.session_wall_clock_ms() >= 250);

    let project = dir.path().to_string_lossy();
    let first = burin_tui_util::session_catalog::load_project_sessions(&project, 10)
        .expect("canonical session catalog");
    assert_eq!(first.entries[0].id, "s1");
    assert_eq!(first.entries[0].token_count, Some(120));

    // Second turn: per-call tokens add to the prior session baseline while
    // call counts, cost, and wall clock keep growing.
    app.active_prompt_id = Some(8);
    app.runtime.begin_turn_usage();
    app.turn_acc = TurnAccumulator::default();
    app.runtime.mark_running(None);
    app.runtime
        .set_running_started_at(Instant::now() - Duration::from_millis(100));
    apply_render_event(&mut app, &iteration_start());
    apply_render_event(&mut app, &iteration_end(1, 0.03, 250, 55, 0, 0));
    super::super::events::finish_turn(&mut app, super::super::events::TurnOutcome::Completed);

    assert_eq!(app.runtime.usage().llm_calls, 2);
    assert_eq!(app.runtime.llm_call_attempts(), 2);
    assert!(app.runtime.session_wall_clock_ms() >= 350);

    let second = burin_tui_util::session_catalog::load_project_sessions(&project, 10)
        .expect("canonical session catalog after turn 2");
    assert_eq!(second.entries[0].token_count, Some(425));
}
