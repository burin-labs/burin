//! A finished command's output reads back through the
//! shipped binary.
//!
//! The command runner writes output to an artifact under the OS temp
//! directory, outside the workspace. Two faults sent the agent back to rerun a
//! 38-minute test command to see its output:
//!
//! - The summary's head and tail windows came out blank, because the pipeline
//!   read the artifact through the workspace-scoped code index.
//! - The summary hint names `read_command_output({ path })`, and the dispatch
//!   refused that call at the workspace boundary before the tool ran, because
//!   the tool declared `path` a workspace path.
//!
//! A replayed turn cannot name the artifact's real path, which carries a pid
//! and a timestamp. The read therefore names a path outside the workspace that
//! is not an artifact: the boundary refusal fires on any such path, and the
//! tool's own answer ("no command output found") proves the call reached the
//! handler, where hostlib admits only its own artifact namespace. The Harn
//! pipeline test `test_command_output_readback.harn` reads a real artifact by
//! handle and by path.

use serde_json::{json, Value};

mod common;
use common::{
    assert_workspace_was_trusted, run_headless_with_env, write_provider_catalog_with_tool_support,
    AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS, AGENT_TEST_TIMEOUT_SECONDS,
};

#[test]
fn a_finished_commands_summary_and_hinted_read_are_not_refused() {
    let project = tempfile::tempdir().expect("create project");
    let project = project.path();
    let outside = tempfile::tempdir().expect("create outside root");
    let outside_path = outside
        .path()
        .join("harn-command-artifacts-9531/harn-command-cmd_1/combined.txt")
        .to_string_lossy()
        .into_owned();

    let catalog = write_provider_catalog_with_tool_support(
        project,
        "provider-catalog.json",
        true,
        false,
        "native",
    );
    let task = "Print three hundred lines, then read the omitted ones.";
    let mock_path = project.join("llm-mock-command-output-readback.jsonl");
    let rows = common::with_completion_judge(
        [
            common::mock_header(),
            json!({
                "id": "auxiliary", "scope": "default", "consume": "sticky",
                "match": "*", "text": "generic"
            }),
            json!({
                "id": "run-long-output", "scope": "agent.main", "consume": "once",
                "match": format!("*{task}*"),
                "tool_calls": [{ "name": "run", "arguments": { "command": "seq 1 300" } }]
            }),
            json!({
                "id": "read-hinted-path", "scope": "agent.main", "consume": "once",
                "match": "*To read the omitted lines*",
                "tool_calls": [{
                    "name": "read_command_output",
                    "arguments": { "path": outside_path, "offset": 61, "limit": 5 }
                }]
            }),
            json!({
                "id": "done", "scope": "agent.main", "consume": "sticky",
                "match": "*no command output found*",
                "text": "The command finished. The requested output path was not found.\n\n<done>##DONE##</done>"
            }),
        ],
        "The command output was read.",
    );
    std::fs::write(
        &mock_path,
        rows.iter()
            .map(Value::to_string)
            .collect::<Vec<_>>()
            .join("\n")
            + "\n",
    )
    .expect("write deterministic LLM replay");

    let env = [(
        "BURIN_PROVIDER_CATALOG",
        catalog.to_string_lossy().into_owned(),
    )];
    let (stdout, code) = run_headless_with_env(
        project,
        &[
            "--print-json",
            "agent",
            "--model",
            "fixture-fast",
            "--approve",
            "auto",
            "--trust-workspace",
            "--no-web",
            "--timeout",
            AGENT_TEST_TIMEOUT_SECONDS,
            "--inactivity-timeout",
            AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
            "--llm-mock",
            mock_path.to_str().expect("mock path"),
            "--require-tool-call-events",
            "--task",
            task,
        ],
        None,
        &env,
    );

    assert_eq!(code, 0, "{stdout}");
    assert_workspace_was_trusted(&stdout, project);
    let value: Value = serde_json::from_str(stdout.trim()).expect("headless JSON result");
    let calls = value["tool_call_events"].as_array().expect("tool events");

    let events_for = |tool: &str| -> String {
        let events: Vec<&Value> = calls
            .iter()
            .filter(|event| event["tool_name"] == tool)
            .collect();
        assert!(!events.is_empty(), "the {tool} tool fired: {stdout}");
        serde_json::to_string(&events).expect("serialize events")
    };
    let run = events_for("run");
    let summary = &run;
    assert!(
        summary.contains("To read the omitted lines"),
        "300 lines must be summarized with a fetch hint: {run}"
    );

    let read = events_for("read_command_output");
    let answer = &read;
    assert!(
        !answer.contains("Workspace boundary") && !answer.contains("outside the workspace"),
        "the workspace boundary must not refuse the tool the hint names: {read}"
    );
    assert!(
        answer.contains("no command output found"),
        "the read must reach the handler, which refuses a non-artifact path: {read}"
    );
    assert!(
        summary.contains("--- First 60 lines ---\\n1\\n2\\n3\\n"),
        "the summary's head window must show the output, not a blank block: {run}"
    );
}
