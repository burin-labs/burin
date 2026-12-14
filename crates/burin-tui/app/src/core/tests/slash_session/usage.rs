use super::*;

#[test]
fn slash_cost_reports_usage() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.runtime.record_llm_call(100, 50, 0.02);
    app.runtime.record_tool_call();
    let report = run_command(&mut app, &transport, "/cost")
        .expect("ok")
        .expect("a report");
    assert!(report.contains("LLM calls: 1,"));
    assert!(report.contains("tool calls: 1,"));
    assert!(report.contains("100↑/50↓"));
    assert!(report.contains("$0.0200"));
}

#[test]
fn slash_usage_reports_current_session_runtime_counters() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-usage".to_string());
    app.runtime.record_llm_call(1200, 300, 0.25);
    app.runtime.record_llm_call(700, 125, 0.10);
    app.runtime.record_tool_call();
    app.runtime.set_spend_limits(SpendLimits {
        max_cost_usd: Some(1.5),
        max_tokens: Some(50_000),
    });

    let report = run_command(&mut app, &transport, "/usage")
        .expect("ok")
        .expect("usage report");

    assert!(report.contains("Usage for current session (sess-usage):"));
    assert!(report.contains("llm calls: 2"));
    assert!(report.contains("tool calls: 1"));
    assert!(report.contains("input tokens: 1900"));
    assert!(report.contains("output tokens: 425"));
    assert!(report.contains("peak context: 1200"));
    assert!(report.contains("cost: $0.3500 / $1.50"));
    assert!(report.contains("tokens: 2325 / 50000"));
}

#[test]
fn slash_usage_reports_historical_window_rollups() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    app.project_root = dir.path().to_string_lossy().into_owned();
    let path = burin_tui_util::usage_store::project_usage_store_path(&app.project_root);
    let now = burin_tui_util::usage_store::current_epoch_ms();
    let recent = burin_tui_util::usage_store::UsageRecord {
        schema_version: 3,
        recorded_at_ms: now,
        session_id: "sess-recent".to_string(),
        provider: "openrouter".to_string(),
        model: "qwen".to_string(),
        serving_base_url: None,
        inference_boundary_rule: None,
        input_tokens: Some(1200),
        output_tokens: Some(300),
        cache_read_tokens: Some(40),
        cache_write_tokens: Some(10),
        cache_supported: None,
        cost_usd: Some(0.25),
        known_cost_usd: 0.125,
        provider_call_count: Some(1),
        unpriced_calls: Some(0),
        usage_unknown_calls: Some(0),
        surface: None,
        event: None,
        completion_kind: None,
        record_id: None,
        context_hash: None,
    };
    let older = burin_tui_util::usage_store::UsageRecord {
        recorded_at_ms: now.saturating_sub(8 * 24 * 60 * 60 * 1000),
        provider: "anthropic".to_string(),
        model: "sonnet".to_string(),
        input_tokens: Some(5000),
        output_tokens: Some(1000),
        cache_read_tokens: Some(0),
        cache_write_tokens: Some(0),
        cost_usd: Some(1.25),
        known_cost_usd: 1.25,
        ..recent.clone()
    };
    burin_tui_util::usage_store::append_record(&path, &recent).expect("append recent");
    burin_tui_util::usage_store::append_record(&path, &older).expect("append older");

    let report = run_command(&mut app, &transport, "/usage 7d")
        .expect("ok")
        .expect("usage report");

    assert!(report.contains("Usage for 7d by model:"));
    assert!(report.contains(".burin/usage.ndjson"));
    assert!(report.contains("total: 1 usage records"));
    assert!(report.contains("openrouter/qwen: 1 usage records"));
    assert!(report.contains("1200 input / 300 output"));
    assert!(report.contains("cache 40 read / 10 write"));
    assert_eq!(report.matches("$0.2500").count(), 2);
    assert!(!report.contains("anthropic/sonnet"));
}

#[test]
fn slash_usage_labels_completion_surface_rollups() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    app.project_root = dir.path().to_string_lossy().into_owned();
    let path = burin_tui_util::usage_store::project_usage_store_path(&app.project_root);
    let mut record = burin_tui_util::usage_store::UsageRecord {
        schema_version: 3,
        recorded_at_ms: burin_tui_util::usage_store::current_epoch_ms(),
        session_id: "completion-session".to_string(),
        provider: "ollama".to_string(),
        model: "qwen2.5-coder".to_string(),
        serving_base_url: None,
        inference_boundary_rule: None,
        input_tokens: Some(800),
        output_tokens: Some(16),
        cache_read_tokens: Some(0),
        cache_write_tokens: Some(0),
        cache_supported: None,
        cost_usd: Some(0.0),
        known_cost_usd: 0.0,
        provider_call_count: Some(1),
        unpriced_calls: Some(0),
        usage_unknown_calls: Some(0),
        surface: Some("completion".to_string()),
        event: Some("shown".to_string()),
        completion_kind: Some("inline_insert".to_string()),
        record_id: Some("rec-1".to_string()),
        context_hash: Some("sha256:abc".to_string()),
    };
    burin_tui_util::usage_store::append_record(&path, &record).expect("append completion");

    let report = run_command(&mut app, &transport, "/usage today")
        .expect("ok")
        .expect("usage report");

    assert!(report.contains("completion/ollama/qwen2.5-coder: 1 usage records"));
    assert!(report.contains("800 input / 16 output"));
    assert!(!report.contains("at least"));

    record.cost_usd = None;
    record.known_cost_usd = 0.001;
    record.unpriced_calls = Some(1);
    record.usage_unknown_calls = Some(1);
    burin_tui_util::usage_store::append_record(&path, &record).expect("append partial completion");
    let partial = run_command(&mut app, &transport, "/usage today")
        .expect("ok")
        .expect("usage report");
    assert!(partial.contains("completion/ollama/qwen2.5-coder: 2 usage records"));
    assert_eq!(partial.matches("at least $0.0010").count(), 2);
    assert!(partial.contains("1 reported unpriced calls, 1 reported calls with unknown usage"));
}

#[test]
fn slash_usage_reports_empty_historical_store() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    app.project_root = dir.path().to_string_lossy().into_owned();

    let report = run_command(&mut app, &transport, "/usage today")
        .expect("ok")
        .expect("usage report");

    assert!(report.contains("Usage for today by model:"));
    assert!(report.contains("no usage records in this window"));
}
