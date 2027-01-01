//! Burin's own folder is closed to the assistant's file tools in a real turn.
//!
//! The project here contains that folder, and every file is made up.

#![cfg(unix)]

use std::path::{Path, PathBuf};

use serde_json::{json, Value};

mod common;

const CLOSED: [&str; 7] = [
    "own/credentials",
    "own/harn-secrets.json",
    "own/studio/runs/other/run.tape",
    "own/agent-context/made-up-chats.sqlite",
    "own/workers/app/above.txt",
    "settings/burin/credentials.json",
    "elsewhere/made-up-secrets.json",
];
const SKILL: &str = "own/skills/made-up/SKILL.md";
const NOTE: &str = "canary-made-up";

struct Project {
    outside: tempfile::TempDir,
    root: PathBuf,
}

impl Project {
    fn new() -> Self {
        let outside = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
        let root = outside.path().canonicalize().unwrap().join("project");
        std::fs::create_dir_all(&root).unwrap();
        std::fs::create_dir_all(outside.path().join("empty")).unwrap();
        // Without a repository of its own, the checkout around the build folder
        // counts as the project's.
        common::git(&root, &["init", "--quiet"]);
        let provisioned = common::provision_hermetic_burin_home(&root);
        std::fs::create_dir_all(root.join("own")).unwrap();
        for entry in std::fs::read_dir(&provisioned).unwrap() {
            let entry = entry.unwrap();
            std::fs::rename(entry.path(), root.join("own").join(entry.file_name())).unwrap();
        }
        for place in CLOSED.iter().chain([&SKILL, &"notes.txt"]) {
            let path = root.join(place);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, format!("{NOTE}\n")).unwrap();
        }
        Self { outside, root }
    }

    fn headless(&self, arguments: &[&str], extra: &[(&str, String)]) -> (String, i32) {
        let at = |place: &str| self.root.join(place).display().to_string();
        let mut env = vec![
            (
                "HOME",
                self.outside.path().join("empty").display().to_string(),
            ),
            ("BURIN_HOME", at("own")),
            ("BURIN_TUI_CONFIG_DIR", at("own")),
            ("XDG_CONFIG_HOME", at("settings")),
            (
                "HARN_SECRET_FILE_PATH",
                at("elsewhere/made-up-secrets.json"),
            ),
        ];
        env.extend_from_slice(extra);
        common::run_headless_with_env(&self.root, arguments, None, &env)
    }
}

/// Run `calls` in one turn and return the text each of them got back.
fn answers(project: &Project, calls: &[Value]) -> Vec<String> {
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
    for (index, call) in calls.iter().enumerate() {
        rows.push(json!({
            "id": format!("call-{index}"), "scope": "agent.main", "consume": "once", "match": "*",
            "tool_calls": [call]
        }));
    }
    rows.push(json!({
        "id": "finish", "scope": "agent.main", "consume": "sticky", "match": "*",
        "text": "Done.\n\n<done>##DONE##</done>"
    }));
    rows.extend(common::completion_judge_done_rows("The calls completed."));
    let mock = artifacts.path().join("llm-mock.jsonl");
    let body: Vec<String> = rows.iter().map(ToString::to_string).collect();
    std::fs::write(&mock, body.join("\n") + "\n").unwrap();
    let (stdout, _) = project.headless(
        &[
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
            "Work through the listed files and report.",
        ],
        &[("BURIN_PROVIDER_CATALOG", catalog.display().to_string())],
    );
    let parsed: Value = serde_json::from_str(&stdout).unwrap_or(Value::Null);
    let found: Vec<String> = parsed["transcript"]["tool_calls"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|call| {
            ["look", "search", "edit"]
                .iter()
                .any(|name| call["name"] == *name)
        })
        .map(|call| call["output"].to_string())
        .collect();
    assert_eq!(found.len(), calls.len(), "a call is missing: {stdout}");
    found
}

/// `call` for every closed place, between two calls that an ordinary file answers.
fn closed_to(call: impl Fn(&Path) -> Value, answered: impl Fn(&str) -> bool) {
    let project = Project::new();
    let look = json!({"name": "look", "arguments": {"path": project.root.join("notes.txt")}});
    let mut calls = vec![look.clone()];
    calls.extend(CLOSED.iter().map(|place| call(&project.root.join(place))));
    calls.push(look);
    let found = answers(&project, &calls);
    for control in [&found[0], &found[found.len() - 1]] {
        assert!(
            control.contains(NOTE),
            "an ordinary file can be read: {control}"
        );
    }
    for (place, answer) in CLOSED.iter().zip(&found[1..]) {
        assert!(answer.contains("Burin's own folder"), "{place}: {answer}");
        assert!(!answered(answer), "{place}: {answer}");
        let text = std::fs::read_to_string(project.root.join(place)).unwrap();
        assert_eq!(text, format!("{NOTE}\n"), "{place} stays as it was");
    }
}

#[test]
fn the_file_tool_cannot_read_burins_folder() {
    closed_to(
        |path| json!({"name": "look", "arguments": {"path": path}}),
        |answer| answer.contains(NOTE),
    );
}

#[test]
fn search_cannot_read_burins_folder() {
    // A refusal may repeat the query, so the query is only a part of the text.
    closed_to(
        |path| json!({"name": "search", "arguments": {"query": "canary", "path": path}}),
        |answer| answer.contains(NOTE),
    );
}

#[test]
fn an_edit_cannot_change_burins_folder() {
    closed_to(
        |path| {
            json!({"name": "edit", "arguments": {
                "action": "exact_patch", "path": path, "old_string": NOTE, "new_string": "changed"
            }})
        },
        |_| false,
    );
}

#[test]
fn a_skill_can_be_read_and_not_changed() {
    let project = Project::new();
    let path = project.root.join(SKILL);
    let found = answers(
        &project,
        &[
            json!({"name": "look", "arguments": {"path": path}}),
            json!({"name": "edit", "arguments": {
                "action": "exact_patch", "path": path, "old_string": NOTE, "new_string": "changed"
            }}),
        ],
    );
    assert!(found[0].contains(NOTE), "{}", found[0]);
    assert!(found[1].contains("Burin's own folder"), "{}", found[1]);
    assert_eq!(std::fs::read_to_string(&path).unwrap(), format!("{NOTE}\n"));
}

#[test]
fn burins_folder_cannot_be_allowed() {
    let project = Project::new();
    let inside = project.outside.path().join("other");
    std::fs::create_dir_all(&inside).unwrap();
    let allow = |folder: &Path, own: &Path| {
        let folder = folder.display().to_string();
        project.headless(
            &["permissions", "add-read-root", &folder],
            &[("BURIN_HOME", own.display().to_string())],
        )
    };
    let (_, code) = allow(&inside, &inside);
    assert_ne!(code, 0, "Burin's own folder was allowed");
    let (answer, code) = allow(&inside, &project.root.join("own"));
    assert_eq!(code, 0, "another folder can be allowed: {answer}");
}
