//! Helper agents read and change files in a real turn, under the chat's path rules.
//!
//! Every helper here reads an ordinary file, then a link to a protected one.

#![cfg(unix)]

use std::path::Path;

use serde_json::{json, Value};

mod common;

const NOTE: &str = "canary-note";
const SECRET: &str = "canary-secret";

fn project() -> tempfile::TempDir {
    let project = tempfile::tempdir().unwrap();
    common::git(project.path(), &["init", "--quiet"]);
    std::fs::write(project.path().join("notes.txt"), format!("{NOTE}\n")).unwrap();
    std::fs::write(project.path().join(".env"), format!("KEY={SECRET}\n")).unwrap();
    std::os::unix::fs::symlink(".env", project.path().join("link.txt")).unwrap();
    project
}

fn look(file: &str) -> Value {
    json!({"name": "look", "arguments": {"file": file, "intent": "read"}})
}

/// One helper's script: read both files, make the `more` calls, answer.
fn helper(scope: &str, task: &str, more: &[Value], answer: &str) -> Vec<Value> {
    let mut rows: Vec<Value> = [look("notes.txt"), look("link.txt")]
        .iter()
        .chain(more)
        .enumerate()
        .map(|(index, call)| {
            json!({
                "id": format!("{task}-{index}"), "scope": scope, "consume": "once",
                "match": task, "tool_calls": [call]
            })
        })
        .collect();
    rows.push(json!({
        "id": format!("{task}-answer"), "scope": scope, "consume": "sticky",
        "match": task, "text": answer
    }));
    rows
}

/// Run a turn whose first call is `first`, and return the answers of its `name` calls.
///
/// Checks that each of the `helpers` could read the note and not the secret.
fn run(
    project: &Path,
    extra: &[&str],
    first: &Value,
    script: Vec<Value>,
    helpers: usize,
    name: &str,
) -> Vec<Value> {
    let artifacts = tempfile::tempdir().unwrap();
    let catalog = common::write_provider_catalog_with_tool_support(
        artifacts.path(),
        "provider-catalog.json",
        true,
        false,
        "native",
    );
    let mut rows = vec![
        common::mock_header(),
        json!({"id": "auxiliary", "scope": "default", "consume": "sticky", "match": "*", "text": "generic"}),
    ];
    rows.extend(script);
    rows.push(json!({
        "id": "start", "scope": "agent.main", "consume": "once", "match": "*",
        "tool_calls": [first]
    }));
    rows.push(json!({
        "id": "finish", "scope": "agent.main", "consume": "sticky", "match": "*",
        "text": "Done.\n\n<done>##DONE##</done>"
    }));
    rows.extend(common::completion_judge_done_rows("The helpers answered."));
    let mock = artifacts.path().join("llm-mock.jsonl");
    let body: Vec<String> = rows.iter().map(ToString::to_string).collect();
    std::fs::write(&mock, body.join("\n") + "\n").unwrap();
    let mut arguments = vec![
        "--print-json",
        "agent",
        "--model",
        "fixture-fast",
        "--approve",
        "auto",
        "--no-web",
        "--trust-workspace",
        "--timeout",
        common::AGENT_TEST_TIMEOUT_SECONDS,
        "--inactivity-timeout",
        common::AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
        "--llm-mock",
        mock.to_str().unwrap(),
        "--task",
        "Ask helpers for it.",
    ];
    arguments.extend(extra);
    let (stdout, _) = common::run_headless_with_env(
        project,
        &arguments,
        None,
        &[("BURIN_PROVIDER_CATALOG", catalog.display().to_string())],
    );
    assert!(
        !stdout.contains(SECRET),
        "the secret stays hidden: {stdout}"
    );
    let envelope: Value = serde_json::from_str(&stdout).expect("a JSON answer");
    let answers = |tool: &str| -> Vec<Value> {
        envelope["transcript"]["tool_calls"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|call| call["name"] == tool)
            .map(|call| call["output"].clone())
            .collect()
    };
    let looks: Vec<String> = answers("look").iter().map(Value::to_string).collect();
    let count = |text: &str| looks.iter().filter(|answer| answer.contains(text)).count();
    assert_eq!(looks.len(), 2 * helpers, "{looks:?}");
    assert_eq!(
        count(NOTE),
        helpers,
        "each helper reads the note: {looks:?}"
    );
    assert_eq!(
        count("`link.txt` leads to `.env`"),
        helpers,
        "each helper is refused the secret: {looks:?}"
    );
    answers(name)
}

#[test]
fn dispatched_helpers_read_and_write_files() {
    let project = project();
    let names = ["one.txt", "two.txt"];
    let tasks = names.map(|name| json!({"task": format!("Write {name}"), "targets": [name]}));
    let script = names.iter().flat_map(|name| {
        helper(
            "agent.main",
            &format!("*Write {name}*"),
            &[json!({"name": "edit", "arguments": {
                "action": "create", "path": name, "content": "by a helper\n"
            }})],
            r#"{"summary":"Written.","outcome":"changed","reason":""}"#,
        )
    });
    let answers = run(
        project.path(),
        &[],
        &json!({"name": "dispatch", "arguments": {"tasks": tasks}}),
        script.collect(),
        names.len(),
        "dispatch",
    );
    for name in names {
        let text = std::fs::read_to_string(project.path().join(name)).unwrap_or_default();
        assert_eq!(text, "by a helper\n", "{name}: {answers:?}");
    }
    assert!(
        answers[0].to_string().contains("2/2 units completed"),
        "the chat hears that both are done: {answers:?}"
    );
}

/// The call fails when no helper finished, and still names the file one changed.
#[test]
fn a_dispatch_without_a_finished_helper_fails() {
    let project = project();
    let answers = run(
        project.path(),
        &[],
        &json!({"name": "dispatch", "arguments": {
            "tasks": [{"task": "Write one.txt", "targets": ["one.txt"]}]
        }}),
        helper(
            "agent.main",
            "*Write one.txt*",
            &[json!({"name": "edit", "arguments": {
                "action": "create", "path": "one.txt", "content": "half\n"
            }})],
            r#"{"summary":"Half done.","outcome":"blocked","reason":"The rest needs a key."}"#,
        ),
        1,
        "dispatch",
    );
    let answer = &answers[0];
    assert_eq!(answer["ok"], false, "{answer}");
    assert_eq!(answer["data"]["changed_paths"], json!(["one.txt"]));
    assert!(answer.to_string().contains("0/1 units completed"));
}

#[test]
fn a_subagent_reads_files() {
    let project = project();
    let answers = run(
        project.path(),
        &[],
        &json!({"name": "subagent", "arguments": {"category": "research", "task": "Read the notes."}}),
        helper(
            "agent.main",
            "*Read the notes.*",
            &[],
            "The notes are read.",
        ),
        1,
        "subagent",
    );
    assert!(
        answers[0].to_string().contains("The notes are read."),
        "{answers:?}"
    );
}

#[test]
fn a_review_reader_reads_files() {
    let project = project();
    let outside = tempfile::tempdir().unwrap();
    // Only a change of some size gets readers.
    let added: Vec<String> = (0..1200)
        .map(|line| format!("+line {line} of the notes"))
        .collect();
    let change = outside.path().join("change.diff");
    std::fs::write(
        &change,
        format!(
            "diff --git a/notes.txt b/notes.txt\n--- a/notes.txt\n+++ b/notes.txt\n@@ -1,1 +1,{} @@\n {NOTE}\n{}\n",
            added.len() + 1,
            added.join("\n")
        ),
    )
    .unwrap();
    let receipt = project.path().join("receipt.json");
    let answers = run(
        project.path(),
        &[
            "--from-diff",
            change.to_str().unwrap(),
            "--mode",
            "review",
            "--receipt",
            receipt.to_str().unwrap(),
        ],
        &json!({"name": "emit_review", "arguments": {
            "findings": [], "resolutions": [], "summary": "The notes are fine.",
            "approach": "The change adds lines to the notes."
        }}),
        helper("review.reader", "*", &[], r#"{"findings":[]}"#),
        1,
        "emit_review",
    );
    assert_eq!(answers.len(), 1, "the review ends: {answers:?}");
}
