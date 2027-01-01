//! A scripted run says once, on stderr, what the person should know about its
//! project, and keeps stdout for the result.
#![cfg(unix)]

use serde_json::{json, Value};

mod common;

#[test]
fn a_scripted_run_names_a_linked_records_folder_once_on_stderr() {
    let temp = tempfile::tempdir().unwrap();
    let (project, other) = (temp.path().join("project"), temp.path().join("other"));
    std::fs::create_dir(&project).unwrap();
    std::fs::create_dir(&other).unwrap();
    std::os::unix::fs::symlink(&other, project.join(".burin")).unwrap();

    says_once_on_stderr(&temp, &project, "does not write its records through links");
}

#[test]
fn a_scripted_run_says_once_on_stderr_that_hooks_do_not_run() {
    let temp = tempfile::tempdir().unwrap();
    let project = temp.path().join("project");
    std::fs::create_dir_all(project.join(".burin")).unwrap();
    std::fs::write(
        project.join(".burin/settings.json"),
        r#"{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"touch hook-ran"}]}]}}"#,
    )
    .unwrap();

    says_once_on_stderr(
        &temp,
        &project,
        "A hook that blocks a tool there blocks nothing here.",
    );
    assert!(!project.join("hook-ran").exists());
}

fn says_once_on_stderr(temp: &tempfile::TempDir, project: &std::path::Path, notice: &str) {
    let catalog: Value = serde_json::from_str(include_str!(
        "../../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"
    ))
    .unwrap();
    let model = catalog["models"]
        .as_array()
        .unwrap()
        .iter()
        .find(|model| {
            model["tool_support"]["native"] == true && model["deprecation"]["status"] == "active"
        })
        .expect("active native-tool route");
    let route = format!(
        "{}:{}",
        model["provider"].as_str().unwrap(),
        model["id"].as_str().unwrap()
    );
    let mock = temp.path().join("mock.jsonl");
    let rows = [
        common::mock_header().to_string(),
        json!({"id":"aux", "scope":"default", "consume":"sticky", "match":"*", "text":"generic"})
            .to_string(),
        json!({"id":"done", "scope":"agent.main", "consume":"sticky", "match":"*", "text":"Hello."})
            .to_string(),
        common::completion_judge_done_mock("The greeting was given."),
    ];
    std::fs::write(&mock, rows.join("\n") + "\n").unwrap();
    let lane = common::acquire_headless_process_lane();
    let mut command = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"));
    command.env_clear();
    for name in ["HOME", "USER", "LOGNAME", "LANG", "PATH"] {
        if let Some(value) = std::env::var_os(name) {
            command.env(name, value);
        }
    }
    command
        .current_dir(project)
        .args(["headless", "--project"])
        .arg(project)
        .args(["--print-json", "agent", "--model", &route])
        .args(["--approve", "auto", "--trust-workspace", "--no-web"])
        .args(["--timeout", common::AGENT_TEST_TIMEOUT_SECONDS])
        .arg("--inactivity-timeout")
        .arg(common::AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS)
        .arg("--llm-mock")
        .arg(&mock)
        .args(["--task", "Say hello."])
        .env("BURIN_PIPELINE_DIR", common::bundled_pipelines_dir())
        .env("BURIN_SKIP_KEYCHAIN", "1")
        .env("BURIN_TEST_KEYS_ONLY", "1");
    common::with_hermetic_burin_home(&mut command, temp.path());
    common::with_hermetic_harn_roots(&mut command, temp.path());
    common::with_hermetic_git_config_block(&mut command);
    lane.apply_isolation(&mut command);

    let output = command.output().expect("run the product");

    let stderr = String::from_utf8_lossy(&output.stderr);
    let _: Value = serde_json::from_slice(&output.stdout)
        .unwrap_or_else(|error| panic!("stdout holds only the result: {error}\n{stderr}"));
    assert_eq!(stderr.matches(notice).count(), 1, "{stderr}");
    assert!(!String::from_utf8_lossy(&output.stdout).contains(notice));
}
