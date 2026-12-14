//! A headless run's own passing run of its required check counts at its stop
//! only on the exact source content it ran on.
//!
//! The pass-5 backlog workers ran `make check` and then the completion gate
//! ran it again on the same committed tree, 136 to 340 seconds a worker. This
//! runs the real `burin headless agent` with `--required-check`: the scripted
//! model runs the check through the `run` tool and stops. Every run of the
//! check appends a line to a log the project's Git ignores, so the line count
//! is who ran it and the log is not source. The negative control edits a
//! source file after the passing run, which must make the gate run the check.

use std::path::Path;

use serde_json::{json, Value};

mod common;

/// The required check: logs each run, and passes while the seed file exists.
const CHECK: &str = "echo ran >> check-runs.log && test -f src/foo.txt";

fn row(id: &str, tool_calls: Value) -> Value {
    json!({"id": id, "scope": "agent.main", "consume": "once", "match": "*", "tool_calls": tool_calls})
}

fn run_with(project: &Path, edit_after: bool) -> Value {
    common::init_seed_repo(project);
    std::fs::write(project.join(".gitignore"), "check-runs.log\n").unwrap();
    let mut rows = vec![
        common::mock_header(),
        json!({"id": "aux", "scope": "default", "consume": "sticky", "match": "*", "text": "generic"}),
        row(
            "check",
            json!([{"name": "run", "arguments": {"command": CHECK}}]),
        ),
    ];
    if edit_after {
        rows.push(row(
            "edit",
            json!([{"name": "edit", "arguments": {
                "action": "create", "path": "src/after.txt", "content": "after\n", "overwrite": true
            }}]),
        ));
    }
    rows.push(
        json!({"id": "done", "scope": "agent.main", "consume": "sticky", "match": "*",
        "text": "The check passes.\n\n<done>##DONE##</done>"}),
    );
    let mock = project.join("reuse-mock.jsonl");
    let body: String = rows.iter().map(|row| format!("{row}\n")).collect();
    std::fs::write(&mock, body).unwrap();
    let catalog = common::write_provider_catalog_with_tool_support(
        project,
        "provider-catalog.json",
        true,
        false,
        "native",
    );
    let mock_arg = mock.to_string_lossy().into_owned();
    let args = [
        "--print-json",
        "agent",
        "--model",
        "fixture-fast",
        "--approve",
        "auto",
        "--trust-workspace",
        "--no-web",
        "--timeout",
        common::AGENT_TEST_TIMEOUT_SECONDS,
        "--inactivity-timeout",
        common::AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
        "--llm-mock",
        &mock_arg,
        "--required-check",
        CHECK,
        "--task",
        "Make sure the check passes.",
    ];
    let (stdout, _code) = common::run_headless_with_env(
        project,
        &args,
        None,
        &[(
            "BURIN_PROVIDER_CATALOG",
            catalog.to_string_lossy().into_owned(),
        )],
    );
    serde_json::from_str(stdout.trim())
        .unwrap_or_else(|error| panic!("one JSON envelope: {error}\n{stdout}"))
}

fn check_runs(project: &Path) -> usize {
    std::fs::read_to_string(project.join("check-runs.log"))
        .unwrap_or_default()
        .lines()
        .count()
}

#[test]
fn a_passing_run_on_the_stopped_tree_is_counted_and_not_run_again() {
    let dir = tempfile::tempdir().unwrap();
    let run = run_with(dir.path(), false);
    let check = &run["completion_receipt"]["required_checks"][0];
    assert_eq!(check["observed"], json!("passed"), "{run}");
    assert_eq!(check["reason"], json!("reused_passing_run"), "{run}");
    assert_eq!(check["runner"], json!("agent_run"), "{run}");
    let tree = check["candidate_tree"].as_str().unwrap_or_default();
    assert_eq!(
        tree.len(),
        64,
        "the receipt names the tree it counted on: {run}"
    );
    assert_eq!(
        check_runs(dir.path()),
        1,
        "only the agent ran the check: {run}"
    );
}

#[test]
fn an_edit_after_the_passing_run_makes_the_gate_run_the_check() {
    let dir = tempfile::tempdir().unwrap();
    let run = run_with(dir.path(), true);
    let check = &run["completion_receipt"]["required_checks"][0];
    assert_eq!(check["observed"], json!("passed"), "{run}");
    assert_eq!(check["runner"], json!("host_project_verifier"), "{run}");
    assert_eq!(
        check_runs(dir.path()),
        2,
        "the gate ran the check on the edited tree: {run}"
    );
}
