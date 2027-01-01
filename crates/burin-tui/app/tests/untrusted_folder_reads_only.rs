//! A headless run in a folder nobody has trusted reads its Git state without
//! running any program the folder's own settings name, its tool servers included. Nobody can answer the
//! trust question there, so the run has to be safe without an answer.
#![cfg(unix)]

use serde_json::json;

mod common;

fn headless_turn(trust: bool) -> (Vec<String>, String) {
    let project = tempfile::tempdir().unwrap();
    let elsewhere = tempfile::tempdir().unwrap();
    let root = project.path().canonicalize().unwrap();
    let ran = common::init_repo_naming_programs(&root);
    let catalog = common::write_provider_catalog_with_tool_support(
        elsewhere.path(),
        "provider-catalog.json",
        true,
        false,
        "native",
    );
    let mock = elsewhere.path().join("llm-mock.jsonl");
    let mut rows = vec![
        common::mock_header(),
        json!({"id": "auxiliary", "scope": "default", "consume": "sticky", "match": "*", "text": "generic"}),
        json!({"id": "finish", "scope": "agent.main", "consume": "sticky", "match": "*",
               "text": "Read it.\n\n<done>##DONE##</done>"}),
    ];
    rows.extend(common::completion_judge_done_rows(
        "The question was answered.",
    ));
    let body: Vec<String> = rows.iter().map(ToString::to_string).collect();
    std::fs::write(&mock, body.join("\n") + "\n").unwrap();
    let mock = mock.to_string_lossy().into_owned();
    let mut arguments = vec!["--print-json"];
    if trust {
        arguments.push("--trust-workspace");
    }
    arguments.extend([
        "agent",
        "--model",
        "fixture-fast",
        "--approve",
        "auto",
        "--no-web",
        "--llm-mock",
        &mock,
        "--timeout",
        common::AGENT_TEST_TIMEOUT_SECONDS,
        "--task",
        "Say what this project is.",
    ]);
    let (stdout, _) = common::run_headless_with_env(
        &root,
        &arguments,
        None,
        &[
            (
                "BURIN_PROVIDER_CATALOG",
                catalog.to_string_lossy().into_owned(),
            ),
            (
                "BURIN_WORKSPACE_TRUST_PATH",
                elsewhere
                    .path()
                    .join("trust.json")
                    .to_string_lossy()
                    .into_owned(),
            ),
        ],
    );
    assert!(
        stdout.contains("Read it."),
        "the turn must have run: {stdout}"
    );
    (ran(), stdout)
}

#[test]
fn a_headless_turn_runs_no_project_program_unless_the_folder_is_trusted() {
    let (ran, stdout) = headless_turn(false);
    assert_eq!(ran, Vec::<String>::new(), "{stdout}");
    let (ran, stdout) = headless_turn(true);
    for program in ["ran-fsmonitor", "ran-server"] {
        assert!(
            ran.iter().any(|name| name == program),
            "the same turn reaches {program} once trusted: {ran:?} {stdout}"
        );
    }
}
