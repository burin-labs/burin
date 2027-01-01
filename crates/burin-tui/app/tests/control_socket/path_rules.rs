//! A path rule in a real headless run: a refused file stays out of every
//! reading tool, and a question about one file of a batch is asked and obeyed.

use super::forwarded_asks::{
    answer, persisted_tool_updates, spawn_mocked_run, wait_for_pending_ask,
};
use super::*;

const PROTECTED: &str = "KEPT-TEXT";
const OPEN: &str = "OPEN-TEXT";

/// A project with two protected files and an open one, and a scripted model
/// that makes one call per turn.
fn write_project(project: &Path, action: &str, calls: &[Value]) -> PathBuf {
    std::fs::create_dir_all(project.join(".burin")).expect("workspace policy directory");
    std::fs::write(
        project.join(".burin/permission-policy.json"),
        json!({"rules": [{"id": "plan", "action": action, "match": {"path": "**/plan*"}}]})
            .to_string(),
    )
    .expect("workspace path rule");
    for (name, text) in [
        ("plan.txt", PROTECTED),
        (".env", PROTECTED),
        ("other.txt", OPEN),
    ] {
        std::fs::write(project.join(name), format!("{text}\n")).expect("project file");
    }
    let mut rows = vec![llm_mock_auxiliary_absorber()];
    for (index, call) in calls.iter().enumerate() {
        rows.push(json!({
            "id": format!("call-{index}"), "scope": "agent.main", "consume": "once", "match": "*",
            "tool_calls": [call],
        }));
    }
    rows.push(done_row("done"));
    write_mock(
        project,
        "llm-mock-path-rules.jsonl",
        &with_completion_judge(rows, "The files were read."),
    )
}

/// What the tools gave the model.
fn tool_output(project: &Path) -> String {
    persisted_tool_updates(&project.join("events"))
        .iter()
        .map(|update| update["raw_output"].to_string())
        .collect()
}

#[test]
fn a_denied_file_stays_out_of_every_reading_tool() {
    let calls = [
        json!({"name": "look", "arguments": {"path": "plan.txt"}}),
        json!({"name": "look", "arguments": {"path": ".env"}}),
        json!({"name": "search", "arguments": {"query": "-TEXT"}}),
        json!({"name": "search", "arguments": {"query": "-TEXT", "path": "plan.txt"}}),
        json!({"name": "bundle", "arguments": {"ops": [
            {"tool": "look", "args": {"path": "plan.txt"}},
            {"tool": "look", "args": {"path": "other.txt"}},
        ]}}),
    ];
    let project = socket_project_dir();
    let project = project.path();
    let mock = write_project(project, "deny", &calls);
    let run = finish(spawn_mocked_run(
        project, &mock, None, None, false, None, None,
    ));
    let output = tool_output(project);
    assert!(!output.contains(PROTECTED), "{output}");
    // The search and the batch both reached the open file.
    assert!(
        output.matches(OPEN).count() >= 2,
        "{output}\n{}",
        run.stdout
    );
}

#[test]
fn a_question_inside_a_batch_is_asked_and_obeyed() {
    for allow in [true, false] {
        let call = json!({"name": "bundle", "arguments": {"ops": [
            {"tool": "look", "args": {"path": "plan.txt"}},
            {"tool": "look", "args": {"path": "other.txt"}},
        ]}});
        let project = socket_project_dir();
        let project = project.path();
        let mock = write_project(project, "ask", &[call]);
        let socket_home = socket_home();
        let socket = socket_path(&socket_home);
        let mut spawned = spawn_mocked_run(project, &mock, Some(&socket), None, false, None, None);
        let ask = wait_for_pending_ask(&socket, &mut spawned.child);
        assert_eq!(ask["tool"], "look", "{ask}");
        assert!(ask["input"].to_string().contains("plan.txt"), "{ask}");
        answer(
            &socket,
            json!({
                "jsonrpc": "2.0", "id": ask["requestId"],
                "result": {"outcome": if allow { "allow" } else { "deny" }, "reason": "fixture"},
            }),
        );
        finish(spawned);
        let output = tool_output(project);
        assert_eq!(output.contains(PROTECTED), allow, "{output}");
        assert!(output.contains(OPEN), "{output}");
    }
}
