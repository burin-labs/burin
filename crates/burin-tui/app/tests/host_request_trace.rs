//! Value-free caller attribution through the actual linked headless process.

use std::path::Path;

use serde_json::Value;

mod common;
use common::{mock_header, run_headless_with_env, write_provider_catalog_with_tool_support};

#[test]
fn distinct_pipeline_callers_and_repeated_shapes_reach_the_headless_record_without_values() {
    let project = tempfile::tempdir().expect("trace project");
    let catalog = write_provider_catalog_with_tool_support(
        project.path(),
        "trace-catalog.json",
        true,
        false,
        "native",
    );
    let pipeline =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/host_request_trace.harn");
    // This pipeline makes no model calls. Explicit replay mode keeps provider
    // I/O out of its run authority instead of treating the synthetic catalog
    // provider as a live network destination.
    let replay = project.path().join("trace-replay.jsonl");
    std::fs::write(&replay, format!("{}\n", mock_header())).expect("write empty replay");
    let (stdout, code) = run_headless_with_env(
        project.path(),
        &[
            "--print-json",
            "agent",
            "--model",
            "fixture-fast-2026",
            "--approve",
            "auto",
            "--no-web",
            "--llm-mock",
            replay.to_str().expect("replay path"),
            "--timeout",
            "60",
            "--inactivity-timeout",
            "30",
            "--task",
            "Observe the host trace.",
        ],
        None,
        &[
            (
                "BURIN_PROVIDER_CATALOG",
                catalog.to_string_lossy().into_owned(),
            ),
            ("BURIN_PIPELINE", pipeline.to_string_lossy().into_owned()),
        ],
    );
    assert_eq!(code, 0, "real headless turn must complete: {stdout}");
    let value: Value = serde_json::from_str(&stdout).expect("turn envelope");
    assert_eq!(value["completed"], true);
    assert_eq!(value["assistant_text"], "Trace ready.");
    let all_requests = value["host_requests"].as_array().expect("host requests");
    let requests: Vec<_> = all_requests
        .iter()
        .filter(|request| {
            request["operation"] == "host/call:project.metadata_set"
                && request["trace"]["arguments"].get("candidates").is_some()
        })
        .collect();
    assert_eq!(
        requests.len(),
        3,
        "both real functions and repeated call must run: {all_requests:?}"
    );
    assert_eq!(requests[0], requests[1]);
    for (request, function, length) in [
        (requests[0], "scan_candidates", 2),
        (requests[2], "scan_turn", 0),
    ] {
        let trace = &request["trace"];
        assert_eq!(trace["caller"]["function"], function);
        let module = trace["caller"]["module"].as_str().expect("measured module");
        assert_eq!(
            Path::new(module).canonicalize().unwrap(),
            pipeline.canonicalize().unwrap()
        );
        assert_eq!(trace["arguments"]["path"]["value_type"], "string");
        assert_eq!(trace["arguments"]["command"]["value_type"], "string");
        assert_eq!(trace["arguments"]["candidates"]["value_type"], "list");
        assert_eq!(trace["arguments"]["candidates"]["list_length"], length);
    }
    let trace_json = serde_json::to_string(all_requests).expect("serialize trace");
    for sentinel in [
        "trace-sentinel-path",
        "trace-sentinel-command",
        "trace-sentinel-member",
    ] {
        assert!(
            !trace_json.contains(sentinel),
            "argument value leaked: {sentinel}"
        );
    }
}
