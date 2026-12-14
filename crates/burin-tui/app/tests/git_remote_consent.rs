//! Commands that rewrite a remote or discard
//! uncommitted work are refused or asked for on the shipped headless path.
//!
//! Harn labels a forced push (`+main`) and a remote deletion (`:main`,
//! `--delete`) `git_force_push`; only the forced push is on the never-approvable
//! floor. Headless `--approve auto` approves the deletion by design, but the
//! approval's reason used to stop at Harn, so the run's own receipt showed the
//! deletion as a plain success. The TUI's prompt for the same shapes is pinned
//! in `core::runtime::tests`, and the structured `git` tool's push fields in
//! `test_git_tool.harn` (headless does not offer that tool).
//!
//! Each leg drives one replayed turn against a real bare remote inside the
//! workspace, so the OS sandbox never stands in for consent. The observation is
//! the remote's refs, not the tool's wording. The `auto` leg is the positive
//! control: the deletion really reaches the remote there, which proves the
//! surviving branch in the strict leg was the refusal's doing.

use serde_json::{json, Value};
use std::path::{Path, PathBuf};

mod common;
use common::{
    git, init_seed_repo, run_headless_with_env, write_provider_catalog_with_tool_support,
    AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS, AGENT_TEST_TIMEOUT_SECONDS,
};

struct Repo {
    _dir: tempfile::TempDir,
    project: PathBuf,
    remote: PathBuf,
    remote_main: String,
}

impl Repo {
    /// A project whose `origin` is a bare repository inside the workspace,
    /// holding `main` at commit B and a `feature` branch. Local `main` is reset
    /// to commit A, so `+main` would rewind the remote.
    fn new() -> Self {
        let dir = tempfile::tempdir().expect("temp project");
        let project = dir.path().canonicalize().expect("canonical project");
        init_seed_repo(&project);
        let remote = project.join("remote.git");
        git(
            &project,
            &["init", "-q", "--bare", "-b", "main", "remote.git"],
        );
        git(
            &project,
            &["remote", "add", "origin", remote.to_str().unwrap()],
        );
        std::fs::write(project.join("src/foo.txt"), "SECOND\n").unwrap();
        git(&project, &["commit", "-q", "-am", "second"]);
        git(&project, &["push", "-q", "origin", "main", "main:feature"]);
        git(&project, &["reset", "-q", "--hard", "HEAD~1"]);
        let remote_main = rev(&remote, "refs/heads/main").expect("remote main");
        Self {
            _dir: dir,
            project,
            remote,
            remote_main,
        }
    }

    fn remote_ref(&self, name: &str) -> Option<String> {
        rev(&self.remote, name)
    }
}

fn rev(git_dir: &Path, name: &str) -> Option<String> {
    let out = std::process::Command::new("git")
        .arg("--git-dir")
        .arg(git_dir)
        .args(["rev-parse", "--verify", "-q", name])
        .output()
        .expect("spawn git");
    out.status
        .success()
        .then(|| String::from_utf8_lossy(&out.stdout).trim().to_string())
}

/// Replays one tool call per entry, in order, then finishes.
fn run_turn(repo: &Repo, calls: &[Value], extra: &[&str]) -> (Value, String) {
    let catalog = write_provider_catalog_with_tool_support(
        &repo.project,
        "provider-catalog.json",
        true,
        false,
        "native",
    );
    let mock = repo.project.join("llm-mock.jsonl");
    let mut rows = vec![
        common::mock_header(),
        json!({"id": "auxiliary", "scope": "default", "consume": "sticky", "match": "*", "text": "generic"}),
    ];
    for (index, call) in calls.iter().enumerate() {
        rows.push(json!({
            "id": format!("call-{index}"), "scope": "agent.main", "consume": "once",
            "match": "*", "tool_calls": [call]
        }));
    }
    rows.push(json!({
        "id": "finish", "scope": "agent.main", "consume": "sticky",
        "match": "*", "text": "Done.\n\n<done>##DONE##</done>"
    }));
    rows.extend(common::completion_judge_done_rows(
        "The git probe turn ran.",
    ));
    let body: Vec<String> = rows.iter().map(Value::to_string).collect();
    std::fs::write(&mock, body.join("\n") + "\n").expect("write llm mock");

    let mut args: Vec<&str> = vec![
        "--print-json",
        "agent",
        "--model",
        "fixture-fast",
        "--trust-workspace",
        "--no-web",
        "--timeout",
        AGENT_TEST_TIMEOUT_SECONDS,
        "--inactivity-timeout",
        AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
        "--llm-mock",
        mock.to_str().unwrap(),
        "--require-tool-call-events",
        "--task",
        "run the git probe",
    ];
    args.extend_from_slice(extra);
    let env = [(
        "BURIN_PROVIDER_CATALOG",
        catalog.to_string_lossy().into_owned(),
    )];
    let (stdout, _code) = run_headless_with_env(&repo.project, &args, None, &env);
    let value: Value = serde_json::from_str(stdout.trim())
        .unwrap_or_else(|err| panic!("headless JSON result ({err}): {stdout}"));
    (value, stdout)
}

fn run_call(command: &str) -> Value {
    json!({"name": "run", "arguments": {"command": command}})
}

/// Every tool event the turn produced, so a refusal can be shown to have been
/// reached rather than inferred from a missing effect.
fn tool_events(value: &Value, stdout: &str) -> String {
    let events = value["tool_call_events"]
        .as_array()
        .unwrap_or_else(|| panic!("tool_call_events present: {stdout}"));
    serde_json::to_string(events).unwrap()
}

#[test]
fn approved_remote_deletion_reaches_the_remote_and_names_the_escape() {
    let repo = Repo::new();
    assert!(repo.remote_ref("refs/heads/feature").is_some());
    let (value, stdout) = run_turn(
        &repo,
        &[
            run_call("git push origin +main"),
            run_call("git push origin :feature"),
        ],
        &["--approve", "auto"],
    );
    let events = tool_events(&value, &stdout);
    assert_eq!(
        repo.remote_ref("refs/heads/main").as_deref(),
        Some(repo.remote_main.as_str()),
        "the floor refuses a forced push even under auto: {events}"
    );
    assert!(
        repo.remote_ref("refs/heads/feature").is_none(),
        "positive control: under auto the approved deletion must reach the remote: {events}"
    );
    let deletion = value["host_requests"]
        .as_array()
        .into_iter()
        .flatten()
        .find_map(|request| request.get("permission"))
        .unwrap_or_else(|| panic!("the run must record the permission verdict: {stdout}"));
    assert_eq!(deletion["approved"], true, "{deletion}");
    let reason = deletion["reason"].as_str().unwrap_or_default();
    assert!(
        reason.contains("outside the authorized workspace envelope")
            && reason.contains("git_force_push"),
        "the receipt must name the escape and its label instead of hiding it: {reason}"
    );
}

#[test]
fn strict_policy_refuses_remote_deletion() {
    let repo = Repo::new();
    let (value, stdout) = run_turn(
        &repo,
        &[
            run_call("git push origin :feature"),
            run_call("git push --delete origin feature"),
        ],
        &["--approve", "auto", "--command-policy", "strict"],
    );
    let events = tool_events(&value, &stdout);
    assert!(
        events.contains("git push origin :feature"),
        "the call ran: {events}"
    );
    assert!(
        repo.remote_ref("refs/heads/feature").is_some(),
        "strict policy must refuse both deletion shapes: {events}"
    );
}
