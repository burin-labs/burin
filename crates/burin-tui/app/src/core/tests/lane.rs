//! Integration coverage for `/lane` tick decisions through `handle_tick`.

use super::*;
use burin_tui_engine::ChannelTransport;
use serde_json::Value;
use std::time::Duration;

#[test]
fn due_lane_tick_writes_receipt_before_submitting_prompt() {
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let charter = dir.path().join("charter.md");
    std::fs::write(&charter, "work").expect("charter");
    let mut app = App::new_with_project_root(dir.path().display().to_string());
    app.session_id = Some("lane-session".to_string());
    app.lane = super::super::LaneState::new(
        burin_tui_util::lane_config::LaneConfig {
            enabled: true,
            charter_path: charter.display().to_string(),
            interval_seconds: 1,
            max_continuations_per_hour: 2,
            spend_cap_usd: 50.0,
            offboard_recipient: None,
        },
        std::time::Instant::now() - Duration::from_secs(2),
        dir.path(),
    );
    let (transport, mut requests) = ChannelTransport::for_test();

    assert!(super::super::lane::handle_tick(&mut app, &transport).expect("tick"));

    let receipt_path = dir.path().join(".burin/lane-receipts.ndjson");
    let receipt: Value = serde_json::from_str(
        std::fs::read_to_string(receipt_path)
            .expect("receipt exists before request assertion")
            .trim(),
    )
    .expect("receipt json");
    assert_eq!(receipt["action"], "continue");
    assert_eq!(receipt["reason"], "timer_elapsed");
    let frame = requests.try_recv().expect("prompt request");
    assert_eq!(frame["method"], "session/prompt");
    let prompt = frame["params"]["prompt"][0]["text"]
        .as_str()
        .expect("continuation prompt text");
    assert!(prompt.contains(&charter.display().to_string()));
    assert!(
        prompt.contains("known-red") && prompt.contains("ripcord"),
        "continuation must teach known-red → ripcord (bc#5160): {prompt}"
    );
    assert!(
        app.host_session_controls.lane_mode(),
        "active lane tick must keep lane_mode projected"
    );
}

#[test]
fn cap_boundary_offboards_with_model_cost_and_no_new_prompt() {
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let charter = dir.path().join("charter.md");
    std::fs::write(&charter, "work").expect("charter");
    let mut app = App::new_with_project_root(dir.path().display().to_string());
    app.settings_config_path = Some(dir.path().join("config.json"));
    app.session_id = Some("lane-session".to_string());
    app.notification_config.channels.desktop = false;
    app.notification_config.channels.sound = false;
    app.notification_config.channels.bell = false;
    app.lane = super::super::LaneState::new(
        burin_tui_util::lane_config::LaneConfig {
            enabled: true,
            charter_path: charter.display().to_string(),
            interval_seconds: 60,
            max_continuations_per_hour: 2,
            spend_cap_usd: 2.0,
            offboard_recipient: Some("control-session".to_string()),
        },
        std::time::Instant::now(),
        dir.path(),
    );
    app.lane.note_turn_boundary();
    app.runtime.record_llm_call(10, 5, 2.5);
    let usage_path = burin_tui_util::usage_store::project_usage_store_path(dir.path());
    let usage = burin_tui_util::usage_store::UsageRecord::new(
        burin_tui_util::usage_store::current_epoch_ms(),
        "lane-session",
        "openai",
        "gpt-test",
        burin_tui_util::usage_store::UsageDelta {
            input_tokens: 10,
            output_tokens: 5,
            cost_usd: 2.5,
            ..Default::default()
        },
    )
    .expect("usage");
    burin_tui_util::usage_store::append_record(usage_path, &usage).expect("append usage");
    let (transport, mut requests) = ChannelTransport::for_test();

    assert!(super::super::lane::handle_tick(&mut app, &transport).expect("tick"));

    assert!(!app.lane.is_active());
    assert!(
        requests.try_recv().is_err(),
        "offboard must not start a turn"
    );
    let receipt: Value = serde_json::from_str(
        std::fs::read_to_string(dir.path().join(".burin/lane-receipts.ndjson"))
            .expect("receipt")
            .trim(),
    )
    .expect("receipt json");
    assert_eq!(receipt["action"], "offboard");
    assert_eq!(receipt["perModel"][0]["model"], "gpt-test");
    assert_eq!(receipt["perModel"][0]["known_cost_usd"], 2.5);
    assert!(receipt["perModel"][0]["cost_usd"].is_null());
    assert_eq!(receipt["perModel"][0]["unreported_cost_records"], 1);
    assert_eq!(receipt["offboardDelivery"]["sent"], true);
    let inbox = dir.path().join(".burin/agents/control-session.inbox");
    assert_eq!(std::fs::read_dir(inbox).expect("inbox").count(), 1);
    assert!(
        !burin_tui_util::lane_config::load_from_path(
            app.settings_config_path.as_deref().expect("config path")
        )
        .enabled
    );
}

#[test]
fn ripcord_boundary_stops_with_receipt_and_no_new_prompt() {
    // T0.5 shape: one ripcord after lane start → terminal stop, no prompt.
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let charter = dir.path().join("charter.md");
    std::fs::write(&charter, "work").expect("charter");
    let mut app = App::new_with_project_root(dir.path().display().to_string());
    app.settings_config_path = Some(dir.path().join("config.json"));
    app.session_id = Some("lane-session".to_string());
    app.notification_config.channels.desktop = false;
    app.notification_config.channels.sound = false;
    app.notification_config.channels.bell = false;
    app.lane = super::super::LaneState::new(
        burin_tui_util::lane_config::LaneConfig {
            enabled: true,
            charter_path: charter.display().to_string(),
            interval_seconds: 1,
            max_continuations_per_hour: 2,
            spend_cap_usd: 50.0,
            offboard_recipient: Some("control-session".to_string()),
        },
        std::time::Instant::now() - Duration::from_secs(2),
        dir.path(),
    );
    burin_tui_util::burin_dir::ensure_project_burin_dir(dir.path()).expect("burin dir");
    std::fs::write(
        dir.path().join(".burin/lane-outbox.ndjson"),
        r#"{"type":"ripcord","topic":"t0.5","text":"upstream verify is impossible"}
"#,
    )
    .expect("outbox");
    app.lane.note_turn_boundary();
    let (transport, mut requests) = ChannelTransport::for_test();

    assert!(super::super::lane::handle_tick(&mut app, &transport).expect("tick"));

    assert!(!app.lane.is_active());
    assert!(
        requests.try_recv().is_err(),
        "ripcord must not start a turn"
    );
    let receipt: Value = serde_json::from_str(
        std::fs::read_to_string(dir.path().join(".burin/lane-receipts.ndjson"))
            .expect("receipt")
            .trim(),
    )
    .expect("receipt json");
    assert_eq!(receipt["action"], "ripcord");
    assert_eq!(receipt["reason"], "blocked_upstream");
    assert_eq!(receipt["ripcordText"], "upstream verify is impossible");
    assert_eq!(receipt["offboardDelivery"]["sent"], true);
    // The receipt keeps the wire vocabulary; the notice a person reads must
    // not. It says what happened, what the block is, and that the lane is now
    // waiting on them.
    let notice = app.notice_text().expect("sticky notice");
    assert_eq!(
        notice,
        "Lane stopped, blocked on t0.5: the lane reported it is blocked. \
         It needs you before it can continue."
    );
    assert!(!notice.contains("ripcord"), "internal vocabulary: {notice}");
    assert!(
        !notice.contains("blocked_upstream"),
        "internal vocabulary: {notice}"
    );
    // A later due timer must stay inert after the ripcord stop.
    assert!(!super::super::lane::handle_tick(&mut app, &transport).expect("idle"));
    assert!(requests.try_recv().is_err());
}

#[test]
fn duplicate_ripcord_text_stops_before_continuation_prompt() {
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let charter = dir.path().join("charter.md");
    std::fs::write(&charter, "work").expect("charter");
    burin_tui_util::burin_dir::ensure_project_burin_dir(dir.path()).expect("burin dir");
    let outbox = dir.path().join(".burin/lane-outbox.ndjson");
    // First emission is seeded (as if an older build missed it).
    std::fs::write(
        &outbox,
        r#"{"type":"ripcord","topic":"t","text":"cannot complete without upstream action"}
"#,
    )
    .expect("outbox");
    let mut app = App::new_with_project_root(dir.path().display().to_string());
    app.settings_config_path = Some(dir.path().join("config.json"));
    app.session_id = Some("lane-session".to_string());
    app.notification_config.channels.desktop = false;
    app.notification_config.channels.sound = false;
    app.notification_config.channels.bell = false;
    app.lane = super::super::LaneState::new(
        burin_tui_util::lane_config::LaneConfig {
            enabled: true,
            charter_path: charter.display().to_string(),
            interval_seconds: 60,
            max_continuations_per_hour: 2,
            spend_cap_usd: 50.0,
            offboard_recipient: None,
        },
        std::time::Instant::now(),
        dir.path(),
    );
    let (transport, mut requests) = ChannelTransport::for_test();

    use std::io::Write;
    let mut file = std::fs::OpenOptions::new()
        .append(true)
        .open(&outbox)
        .expect("append");
    writeln!(
        file,
        r#"{{"type":"ripcord","topic":"t","text":"cannot complete without upstream action"}}"#
    )
    .expect("write");
    drop(file);

    app.lane.note_turn_boundary();
    assert!(super::super::lane::handle_tick(&mut app, &transport).expect("dedup"));
    assert!(!app.lane.is_active());
    assert!(requests.try_recv().is_err());
    let receipts =
        std::fs::read_to_string(dir.path().join(".burin/lane-receipts.ndjson")).expect("receipts");
    let last = receipts.lines().last().expect("last receipt");
    let receipt: Value = serde_json::from_str(last).expect("json");
    assert_eq!(receipt["action"], "ripcord");
    assert_eq!(receipt["reason"], "duplicate_ripcord");
    let notice = app.notice_text().expect("sticky notice");
    assert_eq!(
        notice,
        "Lane stopped, blocked on t: the lane reported the same block twice. \
         It needs you before it can continue."
    );
    assert!(!notice.contains("ripcord"), "internal vocabulary: {notice}");
}
