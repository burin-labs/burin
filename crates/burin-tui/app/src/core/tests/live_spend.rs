use super::*;
use burin_tui_engine::ChannelTransport;

fn provider_usage(calls: u64, cost: Option<f64>, known: f64) -> RenderEvent {
    agent_event(
        "provider_usage",
        json!({
            "call_id": format!("call-{calls}"),
            "provider": "anthropic",
            "model": "claude-haiku-5-5",
            "run_usage": {
                "run_id": "run-1",
                "parent_session_id": "",
                "lineage_known": true,
                "provider_call_count": calls,
                "input_tokens": calls * 100,
                "output_tokens": calls * 10,
                "cache_read_tokens": 0,
                "cache_write_tokens": 0,
                "cost_usd": cost,
                "known_cost_usd": known,
                "unpriced_calls": u64::from(cost.is_none()),
                "usage_unknown_calls": u64::from(cost.is_none())
            }
        }),
    )
}

#[test]
fn live_spend_reaches_the_footer_before_the_first_iteration() {
    let mut app = App::new();
    app.runtime.begin_turn_usage();
    apply_render_event(&mut app, &provider_usage(1, None, 0.0));
    assert!(
        app.runtime.spent().is_floor,
        "unknown price must not appear free"
    );
    apply_render_event(&mut app, &provider_usage(2, None, 0.001));
    assert_eq!(app.runtime.spent().usd, 0.001);
    assert!(app.runtime.spent().is_floor);
    assert_eq!(app.turn_acc.llm_call_count, 0);
}

#[test]
fn live_spend_keeps_late_judges_and_iteration_usage_records() {
    let root = canonical_tempdir().unwrap();
    let mut app = App::new();
    app.project_root = root.path().to_string_lossy().into_owned();
    app.session_id = Some("s1".into());
    app.runtime.begin_turn_usage();
    apply_render_event(&mut app, &provider_usage(8, Some(0.00681687), 0.00681687));
    apply_render_event(
        &mut app,
        &agent_event(
            "iteration_end",
            json!({
                "iterationInfo": {
                    "provider": "anthropic", "model": "claude-haiku-5-5",
                    "run_usage": {
                        "provider_call_count": 8, "input_tokens": 800, "output_tokens": 80,
                        "cache_read_tokens": 0, "cache_write_tokens": 0,
                        "cost_usd": 0.00681687, "known_cost_usd": 0.00681687
                    }
                }
            }),
        ),
    );
    apply_render_event(&mut app, &provider_usage(10, Some(0.00923817), 0.00923817));
    assert!((app.runtime.spent().usd - 0.00923817).abs() < 1e-12);
    assert!(!app.runtime.spent().is_floor);
    let records = burin_tui_util::usage_store::read_records(
        burin_tui_util::usage_store::project_usage_store_path(&app.project_root),
    )
    .unwrap();
    assert_eq!(records.len(), 1);
    assert!((records[0].known_cost_usd - 0.00681687).abs() < 1e-12);
    assert_eq!(records[0].input_tokens, Some(800));
    // A replayed old preparation event cannot replace settled live spend.
    let RenderEvent::Notification { method, mut params } = provider_usage(1, None, 0.0) else {
        unreachable!()
    };
    params["replayed"] = json!(true);
    apply_render_event(&mut app, &RenderEvent::Notification { method, params });
    assert!((app.runtime.spent().usd - 0.00923817).abs() < 1e-12);
    assert!(!app.runtime.spent().is_floor);
}

fn spend_for_run(app: &mut App, run: &str, calls: u64, cost: Option<f64>, known: f64) {
    let RenderEvent::Notification { method, mut params } = provider_usage(calls, cost, known)
    else {
        unreachable!()
    };
    params["run_usage"]["run_id"] = json!(run);
    apply_render_event(app, &RenderEvent::Notification { method, params });
}

#[test]
fn live_spend_survives_actual_consecutive_turn_entries() {
    let root = canonical_tempdir().unwrap();
    write_canonical_session(root.path(), "s1", "spend", "2026-11-01T00:00:00Z");
    let mut app = App::new_with_project_root(root.path().to_string_lossy().into_owned());
    app.session_id = Some("s1".into());
    let (transport, _requests) = ChannelTransport::for_test();
    for (index, (preparation, early_total, final_cost, final_total)) in [
        (1.0, 1.0, 1.1, 1.1),
        (0.2, 1.3, 0.4, 1.5),
        (2.0, 3.5, 2.1, 3.6),
    ]
    .into_iter()
    .enumerate()
    {
        app.submit_text(&transport, "next task").unwrap();
        assert!(
            app.active_prompt_id.is_some(),
            "the prompt must enter a turn"
        );
        assert!(app.turn_acc.live_spend_checkpoint().is_none());
        let run = format!("run-{index}");
        spend_for_run(&mut app, &run, 1, Some(preparation), preparation);
        assert!((app.runtime.spent().usd - early_total).abs() < 1e-12);
        let RenderEvent::Notification { params, .. } =
            provider_usage(1, Some(preparation), preparation)
        else {
            unreachable!()
        };
        apply_render_event(
            &mut app,
            &agent_event(
                "iteration_end",
                json!({
                    "iterationInfo": {
                        "provider": "anthropic", "model": "claude-haiku-5-5",
                        "run_usage": params["run_usage"]
                    }
                }),
            ),
        );
        let records = burin_tui_util::usage_store::read_records(
            burin_tui_util::usage_store::project_usage_store_path(&app.project_root),
        )
        .unwrap();
        assert_eq!(records.len(), index + 1);
        assert!((records[index].known_cost_usd - preparation).abs() < 1e-12);
        spend_for_run(&mut app, &run, 2, Some(final_cost), final_cost);
        assert!((app.runtime.spent().usd - final_total).abs() < 1e-12);
        super::super::events::finish_turn(&mut app, super::super::events::TurnOutcome::Completed);
    }
}

#[test]
fn live_spend_adds_restored_cost_once_and_retains_an_unpriced_floor() {
    use harn_session_store::{SessionStore, SqliteSessionStore, UpdateSession};
    let root = canonical_tempdir().unwrap();
    write_canonical_session(root.path(), "s1", "spend", "2026-11-01T00:00:00Z");
    let store = SqliteSessionStore::open(
        burin_tui_util::session_catalog::canonical_session_store_path(
            &root.path().to_string_lossy(),
        ),
    )
    .unwrap();
    tokio::runtime::Runtime::new()
        .unwrap()
        .block_on(store.update(
            "s1",
            UpdateSession {
                usage_cost_usd_micros: Some(2_500_000),
                ..UpdateSession::default()
            },
        ))
        .unwrap();
    let mut app = App::new_with_project_root(root.path().to_string_lossy().into_owned());
    app.adopt_loaded_session_snapshot("s1", &json!({}));
    assert_eq!(app.runtime.spent().usd, 2.5);
    let (transport, mut requests) = ChannelTransport::for_test();
    app.sync_session_inputs(&transport).unwrap();
    if !app.session_inputs_ready() {
        let inputs = requests.try_recv().unwrap();
        assert_eq!(inputs["method"], burin_tui_protocol::method::SESSION_INPUTS);
        apply_render_event(
            &mut app,
            &RenderEvent::Response {
                id: inputs["id"].clone(),
                result: json!({"applied": true, "inputs": []}),
            },
        );
    }
    assert!(app.session_inputs_ready());
    app.submit_text(&transport, "resumed task").unwrap();
    assert!(app.active_prompt_id.is_some());
    spend_for_run(&mut app, "resumed-1", 1, None, 0.2);
    assert!((app.runtime.spent().usd - 2.7).abs() < 1e-12);
    assert!(app.runtime.spent().is_floor);
    super::super::events::finish_turn(&mut app, super::super::events::TurnOutcome::Completed);
    app.submit_text(&transport, "second resumed task").unwrap();
    assert!(app.active_prompt_id.is_some());
    spend_for_run(&mut app, "resumed-2", 1, Some(0.3), 0.3);
    assert!((app.runtime.spent().usd - 3.0).abs() < 1e-12);
    assert!(app.runtime.spent().is_floor);
}
