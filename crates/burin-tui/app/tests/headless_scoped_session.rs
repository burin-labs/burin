mod common;
#[allow(dead_code)]
#[path = "support/reasoning_provider.rs"]
mod reasoning_provider;

use serde_json::Value;

#[test]
fn headless_persists_and_replays_all_calls_from_the_selected_session_store() {
    let _environment =
        reasoning_provider::isolate_provider_environment(&common::bundled_pipelines_dir());
    let provider = reasoning_provider::Provider::start(false);
    let project = tempfile::tempdir().unwrap();
    let state_parent = tempfile::tempdir().unwrap();
    let state = state_parent.path().join(".harn");
    let run_root = tempfile::tempdir().unwrap();
    let host_config = provider
        .host_config(project.path())
        .to_string_lossy()
        .into_owned();
    let (stdout, code) = common::run_headless_with_env(
        project.path(),
        &[
            "--print-json",
            "agent",
            "--model",
            "groq/openai/gpt-oss-120b",
            "--approve",
            "auto",
            "--trust-workspace",
            "--no-web",
            "--needs-link",
            "false",
            "--timeout",
            common::AGENT_TEST_TIMEOUT_SECONDS,
            "--inactivity-timeout",
            common::AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
            "--task",
            "Reply with the single word ready. Do not use tools.",
        ],
        None,
        &[
            ("GROQ_BASE_URL", format!("{}/groq/v1", provider.root())),
            ("HARN_HOST_PROVIDERS_CONFIG", host_config.clone()),
            ("HARN_PROVIDERS_CONFIG", host_config),
            ("GROQ_API_KEY", "synthetic-loopback-fixture".into()),
            ("BURIN_CACHE_DISABLE", "1".into()),
            ("HARN_STATE_DIR", state.to_string_lossy().into_owned()),
            (
                "HARN_RUN_DIR",
                run_root.path().to_string_lossy().into_owned(),
            ),
        ],
    );
    let output: Value = serde_json::from_str(&stdout).expect("headless envelope");
    assert_eq!(code, 0, "headless completion: {output}");
    let requests = provider.requests();
    assert!(
        requests.len() == 2,
        "classifier and actor must reach the provider without a completion judge"
    );
    let session_id = output["session_id"].as_str().expect("session id");
    assert_eq!(
        output["conversation_artifacts"]["session_store"].as_str(),
        state.join("session-store.sqlite").to_str()
    );
    let default_row = burin_tui_util::session_catalog::describe_project_session(
        &project.path().to_string_lossy(),
        session_id,
    )
    .expect("inspect the default store if present");
    assert!(
        default_row.is_none(),
        "the headless session must not be duplicated in the project-local store: {default_row:?}"
    );
    // The catalog readers behind the picker and resume must find the session in
    // the selected store, and only there.
    let state_env = [("HARN_STATE_DIR", state.to_string_lossy().into_owned())];
    let (listed, list_code) = common::run_headless_with_env(
        project.path(),
        &["--print-json", "sessions", "list"],
        None,
        &state_env,
    );
    assert_eq!(list_code, 0, "sessions list: {listed}");
    assert!(
        listed.contains(session_id),
        "the selected store's session must be listed: {listed}"
    );
    let (inspected, inspect_code) = common::run_headless_with_env(
        project.path(),
        &["--print-json", "sessions", "inspect", session_id],
        None,
        &state_env,
    );
    assert_eq!(inspect_code, 0, "sessions inspect: {inspected}");
    assert!(inspected.contains(session_id), "{inspected}");
    let (default_listing, _) = common::run_headless_with_env(
        project.path(),
        &["--print-json", "sessions", "list"],
        None,
        &[],
    );
    assert!(
        !default_listing.contains(session_id),
        "the default store must not list the custom-store session: {default_listing}"
    );
    let record_path = output["conversation_artifacts"]["run_record"]
        .as_str()
        .unwrap();
    let record: Value = serde_json::from_slice(&std::fs::read(record_path).unwrap()).unwrap();
    let receipts = record["evidence"]["reasoning_receipts"]
        .as_array()
        .expect("reasoning receipts");
    for role in ["burin.classify.task_intent", "agent.main"] {
        assert!(
            receipts.iter().any(|receipt| receipt["call_role"] == role),
            "missing {role}: {record}"
        );
    }
    assert!(receipts
        .iter()
        .all(|receipt| receipt["call_role"] != "completion.judge"));
    reasoning_provider::assert_usage(&record, requests.len());
    let settled_cost = output["usage"]["known_cost_usd"]
        .as_f64()
        .expect("measured settled cost");
    assert!(
        settled_cost > 0.0,
        "the priced fixture must not pass on an unmeasured zero"
    );
    let saved_cost = record["usage"]["known_cost_usd"]
        .as_f64()
        .expect("persisted settled cost");
    let calls: Vec<_> = record["evidence"]["trace_spans"]
        .as_array()
        .expect("recorded call spans")
        .iter()
        .filter(|span| span["kind"] == "llm_call")
        .collect();
    assert_eq!(calls.len(), requests.len());
    let costs: Vec<_> = calls
        .iter()
        .map(|call| call["cost_usd"].as_f64().expect("priced physical call"))
        .collect();
    assert!(costs[0] > 0.0, "the provider calls must be priced");
    assert!(
        costs.iter().all(|cost| (cost - costs[0]).abs() < 1e-12),
        "the fixture sends the same model and token counts for every call: {costs:?}"
    );
    assert!(
        (saved_cost - costs.iter().sum::<f64>()).abs() < 1e-12,
        "the saved total must include every physical call"
    );
    let selected_row = burin_tui_util::session_catalog::describe_project_session_at_store(
        &state.join("session-store.sqlite"),
        &project.path().canonicalize().unwrap(),
        session_id,
    )
    .expect("inspect the selected store")
    .expect("the selected session exists");
    assert_eq!(
        selected_row.token_count,
        Some((requests.len() * 11) as u64),
        "session history must include all physical calls"
    );
    assert_eq!(
        selected_row.cost_usd_micros,
        Some((saved_cost * 1_000_000.0).round() as u64),
        "session metadata must carry the full recorded spend"
    );
    let replay_root = tempfile::tempdir().unwrap();
    let harn = common::bundled_pipelines_dir()
        .parent()
        .unwrap()
        .join("bin")
        .join(format!("harn{}", std::env::consts::EXE_SUFFIX));
    let replay = std::process::Command::new(harn)
        .args([
            "runs",
            "view",
            "--from-session",
            session_id,
            "--session-root",
        ])
        .arg(state_parent.path())
        .arg("--json")
        .env_remove("HARN_STATE_DIR")
        .env("HARN_RUN_DIR", replay_root.path())
        .output()
        .expect("replay saved session with Harn");
    assert!(
        replay.status.success(),
        "Harn session replay failed: {}",
        String::from_utf8_lossy(&replay.stderr)
    );
    let replayed: Value = serde_json::from_slice(
        &std::fs::read(replay_root.path().join(format!("{session_id}.json"))).unwrap(),
    )
    .unwrap();
    reasoning_provider::assert_usage(&replayed, requests.len());
    assert_eq!(
        record["usage"], replayed["usage"],
        "later reads must preserve usage"
    );
    assert_eq!(
        output["usage"]["cost_and_token_coverage"],
        "iteration_events_only"
    );
    assert!(
        (saved_cost - settled_cost).abs() < 1e-12,
        "the natural stop must not add a later judge call"
    );
    for field in ["total_known_cost_usd", "total_cost_usd"] {
        let total = output["usage"][field].as_f64().expect("priced run total");
        assert!(
            (total - saved_cost).abs() < 1e-12,
            "{field} must include every recorded call: {output}"
        );
    }
}
