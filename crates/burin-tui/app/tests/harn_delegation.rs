//! End-to-end parity tests for harn-delegated and recently-native headless
//! subcommands (#1379).
//!
//! Each test runs the real `burin headless` binary with `BURIN_HARN_BINARY`
//! pointed at a fake `harn` shell script. The fake script records the argv it
//! was invoked with (and the `BURIN_PIPELINE_INPUT_JSON` env for the pipeline
//! path) into a capture file, then prints a canned `--json` envelope. We then
//! assert two things, exactly mirroring the TS dispatcher tests in
//! `tui/src/headless/index.test.ts`:
//!
//! 1. the argv / pipeline-input the fake harn received matches the TS contract,
//! 2. the binary's `--print-json` stdout is the unwrapped envelope `data`
//!    (the NDJSON envelope is dropped — direct value out).
//!
//! These are hermetic (no real harn, no network) so they are safe in CI.

#![cfg(unix)]

use std::fs;
use std::io::{Read, Write};
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::mpsc;
use std::thread;
use std::time::Duration;

use burin_tui_util::test_dir::TestDir;
use serde_json::{json, Map, Value};

/// Build a fake `harn` executable that appends each argv element and the
/// `BURIN_PIPELINE_INPUT_JSON` env to `<dir>/capture.txt`, then prints
/// `<envelope>` (a JSON line) to stdout. Returns the script path.
fn fake_harn(dir: &Path, envelope: &str) -> PathBuf {
    let capture = dir.join("capture.txt");
    let script = dir.join("harn");
    // `printf '%s\n'` for each arg so the capture is newline-delimited; dump the
    // pipeline-input env on its own marker line.
    let body = format!(
        ": > '{capture}'\n\
         for a in \"$@\"; do printf 'ARG:%s\\n' \"$a\" >> '{capture}'; done\n\
         printf 'INPUT:%s\\n' \"$BURIN_PIPELINE_INPUT_JSON\" >> '{capture}'\n\
         printf 'STATE:%s\\n' \"$HARN_STATE_DIR\" >> '{capture}'\n\
         printf '%s\\n' '{envelope}'\n",
        capture = capture.display(),
        envelope = envelope,
    );
    burin_tui_util::test_exec::publish_shell_stub(&script, &body)
}

/// Read the captured `ARG:` lines from the fake harn invocation.
fn captured_argv(dir: &Path) -> Vec<String> {
    let text = fs::read_to_string(dir.join("capture.txt")).unwrap_or_default();
    text.lines()
        .filter_map(|l| l.strip_prefix("ARG:"))
        .map(str::to_string)
        .collect()
}

/// Read and parse the captured `BURIN_PIPELINE_INPUT_JSON`.
fn captured_input(dir: &Path) -> Value {
    let text = fs::read_to_string(dir.join("capture.txt")).unwrap_or_default();
    let raw = text
        .lines()
        .find_map(|l| l.strip_prefix("INPUT:"))
        .unwrap_or("");
    serde_json::from_str(raw).unwrap_or(Value::Null)
}

#[derive(Debug, PartialEq, Eq)]
enum CapturedStateDir {
    Missing,
    Empty,
    Path(PathBuf),
}

/// Read the captured caller-selected Harn state without collapsing an absent
/// measurement into an explicitly empty value.
fn captured_state_dir(dir: &Path) -> CapturedStateDir {
    let Ok(text) = fs::read_to_string(dir.join("capture.txt")) else {
        return CapturedStateDir::Missing;
    };
    match text.lines().find_map(|line| line.strip_prefix("STATE:")) {
        None => CapturedStateDir::Missing,
        Some("") => CapturedStateDir::Empty,
        Some(path) => CapturedStateDir::Path(PathBuf::from(path)),
    }
}

#[test]
fn captured_state_dir_distinguishes_missing_from_empty() {
    let fixture = tempfile::TempDir::new().expect("fixture tempdir");
    assert_eq!(
        captured_state_dir(fixture.path()),
        CapturedStateDir::Missing
    );

    fs::write(fixture.path().join("capture.txt"), "STATE:\n")
        .expect("write empty state measurement");
    assert_eq!(captured_state_dir(fixture.path()), CapturedStateDir::Empty);
}

/// Run the `burin headless` binary with a fake harn, returning (stdout JSON,
/// exit code). `project` is the cwd / `--project`.
fn run_headless(dir: &Path, project: &Path, args: &[&str]) -> (Value, i32) {
    let harn = fake_harn(dir, &default_envelope());
    run_headless_with_harn(&harn, project, args)
}

fn run_headless_with_harn(harn: &Path, project: &Path, args: &[&str]) -> (Value, i32) {
    run_headless_with_harn_and_env(harn, project, args, &[])
}

fn run_headless_with_harn_and_env(
    harn: &Path,
    project: &Path,
    args: &[&str],
    env: &[(&str, &str)],
) -> (Value, i32) {
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_burin"));
    cmd.arg("headless")
        .arg("--project")
        .arg(project)
        .arg("--print-json")
        .args(args)
        .env("BURIN_HARN_BINARY", harn)
        .env("BURIN_SKIP_KEYCHAIN", "1")
        .env_remove("HARN_STATE_DIR")
        // Point the pipeline-dir resolver straight at the bundled pipelines so
        // the test does not depend on cwd being the repo root.
        .env("BURIN_PIPELINE_DIR", bundled_pipelines_dir());
    for (key, value) in env {
        cmd.env(key, value);
    }
    let output = cmd.output().expect("run burin headless");
    let stdout = String::from_utf8_lossy(&output.stdout);
    let value: Value = serde_json::from_str(stdout.trim())
        .unwrap_or_else(|e| panic!("stdout not JSON: {e}\n---\n{stdout}"));
    (value, output.status.code().unwrap_or(-1))
}

/// The canned envelope the fake harn prints: `data` = `{ "ok": true, "marker": 7 }`.
fn default_envelope() -> String {
    r#"{"schemaVersion":1,"ok":true,"data":{"ok":true,"marker":7},"error":null,"warnings":[]}"#
        .to_string()
}

fn assert_harn_run_pipeline<'a>(argv: &'a [String], pipeline_suffix: &str) -> &'a [String] {
    assert_eq!(
        argv.first().map(String::as_str),
        Some("run"),
        "argv: {argv:?}"
    );
    let separator = argv
        .iter()
        .position(|arg| arg == "--")
        .unwrap_or_else(|| panic!("argv missing separator: {argv:?}"));
    assert!(
        argv.get(separator.saturating_sub(1))
            .map(|arg| arg.ends_with(pipeline_suffix))
            .unwrap_or(false),
        "argv: {argv:?}"
    );
    &argv[(separator + 1)..]
}

mod common;
use common::{bundled_pipelines_dir, write_provider_catalog_with_tool_support};

fn write_provider_catalog(dir: &Path) -> PathBuf {
    write_provider_catalog_with_tool_support(dir, "provider-catalog.json", false, true, "json")
}

fn write_local_provider_catalog(dir: &Path) -> PathBuf {
    let path = dir.join("local-provider-catalog.json");
    burin_tui_util::model_catalog::model_catalog_test_fixtures::write_fixture_catalog(
        &path,
        &json!({
            "providers": [
                {
                    "id": "fixture-local",
                    "display_name": "Fixture Local",
                    "classification": "local",
                    "endpoint": {
                        "base_url": "http://127.0.0.1:1",
                        "base_url_env": "FIXTURE_LOCAL_BASE_URL"
                    },
                    "local_runtime": { "default_port": 1 },
                    "auth": { "required": false, "env": [] }
                }
            ],
            "models": [
                {
                    "id": "fixture-local-model",
                    "name": "Fixture Local Model",
                    "provider": "fixture-local",
                    "tool_support": {
                        "native": true,
                        "text": true,
                        "preferred_format": "native"
                    }
                }
            ],
            "aliases": [
                {
                    "name": "fixture-local",
                    "model_id": "fixture-local-model",
                    "provider": "fixture-local"
                }
            ],
            "variants": [],
            "qc_defaults": { "fixture-local": "fixture-local-model" }
        })
        .to_string(),
    );
    path
}

fn tempdir() -> TestDir {
    TestDir::new("burin-test-")
}

fn fake_openai_models_server(model_ids: &[&str]) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind fake local runtime");
    let base_url = format!("http://{}", listener.local_addr().expect("local addr"));
    let models = model_ids
        .iter()
        .map(|id| json!({ "id": id, "object": "model" }))
        .collect::<Vec<_>>();
    let body = json!({ "object": "list", "data": models }).to_string();
    // Readiness handshake: signal once the server thread is live and about to
    // accept so the client does not race ahead, mirroring the pattern in
    // `util/src/local_llama_server.rs`.
    let (ready_tx, ready_rx) = mpsc::channel();
    thread::spawn(move || {
        let _ = ready_tx.send(());
        let Ok((mut stream, _)) = listener.accept() else {
            return;
        };
        let mut request = [0_u8; 1024];
        let _ = stream.read(&mut request);
        let response = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            body.len(),
            body
        );
        let _ = stream.write_all(response.as_bytes());
    });
    ready_rx
        .recv_timeout(Duration::from_secs(1))
        .expect("fake openai models server thread ready");
    base_url
}

// ---- pipeline-backed parity ------------------------------------------------

#[test]
fn keys_list_is_native_and_does_not_spawn_harn() {
    let dir = tempdir();
    let (value, code) = run_headless(&dir, &dir, &["keys", "list"]);
    let argv = captured_argv(&dir);
    assert!(argv.is_empty(), "keys should not spawn harn: {argv:?}");
    assert_eq!(value["ok"], json!(true));
    // The listing leads with the active storage backend — the same shape the
    // TUI `/keys list` renders — and only then the (empty) account list.
    let text = value["text"].as_str().expect("keys list text");
    assert!(text.starts_with("Storage: "), "{text}");
    assert!(text.ends_with("No credentials stored."), "{text}");
    assert_eq!(value["payload"]["action"], json!("list"));
    assert_eq!(value["payload"]["count"], json!(0));
    assert_eq!(code, 0);
}

#[test]
fn context_forwards_readiness_payload() {
    let dir = tempdir();
    run_headless(&dir, &dir, &["context"]);
    let argv = captured_argv(&dir);
    assert_harn_run_pipeline(&argv, "knowledge/context.harn");
    let input = captured_input(&dir);
    assert!(input["compact_text"]
        .as_str()
        .unwrap_or_default()
        .contains("Context readiness"));
    let readiness: Value =
        serde_json::from_str(input["readiness_json"].as_str().expect("readiness json"))
            .expect("readiness parses");
    assert_eq!(
        readiness["workspace_service"]["state"],
        json!("not_running")
    );
}

#[test]
fn eval_is_refused_on_this_surface_before_any_harn_dispatch() {
    // `eval/run.harn` is not bundled with the headless binary, so a
    // delegation here could only ever fail. The verb is refused as a typed
    // usage error and Harn is never invoked (bc#7578, bc#7579).
    let dir = tempdir();
    let (value, code) = run_headless(&dir, &dir, &["eval", "smoke"]);
    assert!(
        captured_argv(&dir).is_empty(),
        "harn was invoked for an unserved verb: {:?}",
        captured_argv(&dir)
    );
    assert_eq!(value["ok"], json!(false));
    assert_eq!(value["kind"], json!("unserved_on_surface"));
    assert_eq!(value["subcommand"], json!("eval"));
    assert!(
        value["instead"]
            .as_str()
            .is_some_and(|s| s.contains("run-eval.sh")),
        "{value}"
    );
    assert_eq!(code, 2);
}

#[test]
fn env_profile_delegates_to_the_shared_harn_pipeline() {
    // The profile derivation moved into shared Harn
    // (lib/host/env-profile.harn), which needs no Burin host bridge, so the
    // C7-era native Rust mirror is gone and `env profile` delegates to
    // `workspace/env.harn profile --json` through the pinned harn binary.
    let dir = tempdir();
    fs::write(dir.join("Cargo.toml"), "[package]\nname=\"x\"").expect("write Cargo.toml");
    let harn = fake_harn(
        &dir,
        r#"{"schemaVersion":1,"testCommands":[{"command":"cargo test --target-dir .burin/cache/cargo-target"}]}"#,
    );
    let (value, code) = run_headless_with_harn(&harn, &dir, &["env", "profile", "--root", "."]);
    let argv = captured_argv(&dir);
    assert_harn_run_pipeline(&argv, "workspace/env.harn");
    assert_eq!(value["schemaVersion"], json!(1));
    assert_eq!(
        value["testCommands"][0]["command"],
        json!("cargo test --target-dir .burin/cache/cargo-target")
    );
    assert_eq!(code, 0);
}

#[test]
fn env_sync_show_uses_temporary_harn_state_without_changing_project_state() {
    let fixture = tempfile::TempDir::new().expect("fixture tempdir");
    let project = tempfile::TempDir::new().expect("project tempdir");
    let profile_only_path = "profile-only-cache-7630";
    let harn = fake_harn(
        fixture.path(),
        &json!({
            "schemaVersion": 1,
            "artifactPolicies": [{
                "path": profile_only_path,
                "strategy": "exclude",
                "reason": "fixture profile"
            }]
        })
        .to_string(),
    );

    let ambient_state = fixture.path().join("ambient-state-must-not-win");
    fs::create_dir(&ambient_state).expect("create ambient state control");
    let ambient_state_text = ambient_state.to_string_lossy();
    let (value, code) = run_headless_with_harn_and_env(
        &harn,
        project.path(),
        &["env", "sync", "show"],
        &[("HARN_STATE_DIR", ambient_state_text.as_ref())],
    );
    assert_eq!(code, 0, "{value}");
    assert_eq!(value["kind"], json!("env.sync"));
    assert_eq!(value["action"], json!("show"));
    assert_eq!(value["manifestExists"], json!(false));
    assert!(
        value["manifest"]["paths"]
            .as_array()
            .expect("manifest paths")
            .iter()
            .any(|entry| entry["path"] == profile_only_path),
        "the result must prove the fake profile reached manifest projection: {value}"
    );
    assert_eq!(
        assert_harn_run_pipeline(&captured_argv(fixture.path()), "workspace/env.harn"),
        ["profile", "--json"]
    );
    let CapturedStateDir::Path(first_state) = captured_state_dir(fixture.path()) else {
        panic!(
            "expected a non-empty measured state directory, got {:?}",
            captured_state_dir(fixture.path())
        );
    };
    assert!(
        first_state
            .file_name()
            .and_then(|name| name.to_str())
            .is_some_and(|name| name.starts_with("burin-env-profile-state-")),
        "unexpected temporary state path: {}",
        first_state.display()
    );
    assert!(
        !first_state.starts_with(project.path()),
        "read-only state must live outside the inspected project: {}",
        first_state.display()
    );
    assert_ne!(
        first_state, ambient_state,
        "caller-owned read-only state must override ambient process state"
    );
    assert!(
        !first_state.exists(),
        "caller-owned temporary state must be removed after profile derivation"
    );
    assert!(!project.path().join(".harn").exists());
    assert!(!project.path().join(".burin").exists());
    assert!(!project.path().join(".worktreesync.toml").exists());

    let project_state = project.path().join(".harn");
    fs::create_dir(&project_state).expect("create pre-existing project state");
    let sentinel = project_state.join("sentinel.txt");
    let sentinel_bytes = b"human-owned-state-7630\n";
    fs::write(&sentinel, sentinel_bytes).expect("write project state sentinel");

    let (value, code) = run_headless_with_harn(&harn, project.path(), &["env", "sync", "show"]);
    assert_eq!(code, 0, "{value}");
    let CapturedStateDir::Path(second_state) = captured_state_dir(fixture.path()) else {
        panic!(
            "expected a non-empty measured state directory, got {:?}",
            captured_state_dir(fixture.path())
        );
    };
    assert_ne!(
        second_state, first_state,
        "each derivation owns fresh state"
    );
    assert!(
        second_state
            .file_name()
            .and_then(|name| name.to_str())
            .is_some_and(|name| name.starts_with("burin-env-profile-state-")),
        "unexpected temporary state path: {}",
        second_state.display()
    );
    assert!(!second_state.starts_with(project.path()));
    assert!(!second_state.exists());
    assert_eq!(fs::read(&sentinel).expect("read sentinel"), sentinel_bytes);
    assert_eq!(
        fs::read_dir(&project_state)
            .expect("read project state")
            .map(|entry| entry.expect("state entry").file_name())
            .collect::<Vec<_>>(),
        ["sentinel.txt"]
    );
    assert!(!project.path().join(".burin").exists());
    assert!(!project.path().join(".worktreesync.toml").exists());

    let (value, code) = run_headless_with_harn(
        &harn,
        project.path(),
        &["learn", "accept", "candidate-7630"],
    );
    assert_eq!(code, 0, "{value}");
    let write_argv = captured_argv(fixture.path());
    assert_eq!(
        assert_harn_run_pipeline(&write_argv, "knowledge/learn.harn"),
        ["accept", "candidate-7630"]
    );
    let CapturedStateDir::Path(write_state) = captured_state_dir(fixture.path()) else {
        panic!(
            "expected a non-empty measured state directory, got {:?}",
            captured_state_dir(fixture.path())
        );
    };
    assert_eq!(
        fs::canonicalize(&write_state).expect("canonical write state"),
        fs::canonicalize(&project_state).expect("canonical project state")
    );
    assert!(write_argv.windows(2).any(|pair| {
        pair[0] == "--write-root"
            && fs::canonicalize(&pair[1]).ok() == fs::canonicalize(project.path()).ok()
    }));
    assert_eq!(fs::read(&sentinel).expect("read sentinel"), sentinel_bytes);

    // Forgetting a memory writes the project's session store; listing does not.
    let burin_home = tempdir();
    let home_env = [("BURIN_HOME", burin_home.to_str().expect("utf-8 home"))];
    let (value, code) = run_headless_with_harn_and_env(
        &harn,
        project.path(),
        &["memory", "forget", "learned-command-test"],
        &home_env,
    );
    assert_eq!(code, 0, "{value}");
    let forget_argv = captured_argv(fixture.path());
    assert_eq!(
        assert_harn_run_pipeline(&forget_argv, "knowledge/memory.harn"),
        ["forget", "learned-command-test"]
    );
    assert!(forget_argv.windows(2).any(|pair| {
        pair[0] == "--write-root"
            && fs::canonicalize(&pair[1]).ok() == fs::canonicalize(project.path()).ok()
    }));
    let (value, code) =
        run_headless_with_harn_and_env(&harn, project.path(), &["memory", "list"], &home_env);
    assert_eq!(code, 0, "{value}");
    let list_argv = captured_argv(fixture.path());
    assert_eq!(
        assert_harn_run_pipeline(&list_argv, "knowledge/memory.harn"),
        ["list"]
    );
    // Listing writes nothing in the project. Every memory run, listing too,
    // may write the user-scope store, and only that directory of the home.
    let write_roots = |argv: &[String]| -> Vec<Option<PathBuf>> {
        argv.windows(2)
            .filter(|pair| pair[0] == "--write-root")
            .map(|pair| fs::canonicalize(&pair[1]).ok())
            .collect()
    };
    let user_store = fs::canonicalize(burin_home.join("agent-context"))
        .expect("the memory run creates the user store root");
    assert_eq!(write_roots(&list_argv), [Some(user_store.clone())]);
    assert!(write_roots(&forget_argv).contains(&Some(user_store)));
    // Negative control: a run that is not the memory run gets the project
    // and nothing else, so no user-store grant.
    assert_eq!(
        write_roots(&write_argv),
        [fs::canonicalize(project.path()).ok()]
    );
}

#[test]
fn import_forces_json() {
    let dir = tempdir();
    let (_value, _code) = run_headless(&dir, &dir, &["import", "opencode", "--dry-run"]);
    let argv = captured_argv(&dir);
    assert_eq!(
        assert_harn_run_pipeline(&argv, "knowledge/import.harn"),
        ["opencode", "--dry-run", "--json"]
    );
}

#[test]
fn pr_monitor_collapses_args_and_forces_json_input() {
    let forwarded =
        burin_tui_util::harn_driver::pr_monitor_pipeline_args(&["owner/repo".into(), "123".into()]);
    assert_eq!(forwarded, vec!["owner/repo 123"]);
    let input = burin_tui_util::harn_driver::pipeline_input_for_subcommand(
        "pr-monitor",
        &forwarded,
        "/proj",
        true,
        &Map::new(),
    );
    assert_eq!(input["args"], json!(["owner/repo 123", "--json"]));
    assert_eq!(input["argv"], json!(["owner/repo 123", "--json"]));
    assert_eq!(input["output_format"], json!("json"));
    assert!(
        input.get("emit_result_to_stdio").is_none(),
        "in-process engine input must retain host result capture"
    );
}

#[test]
fn plan_review_headless_forwards_markdown_prompt_schema_and_author_model() {
    let dir = tempdir();
    fs::write(
        dir.join("plan.md"),
        "# Plan\n\n## Steps\n- [ ] Update callers\n\n## Verification\n- [ ] Run happy path",
    )
    .expect("write plan");
    let catalog = write_provider_catalog(&dir);
    let harn = fake_harn(
        &dir,
        r#"{"schemaVersion":1,"ok":true,"data":{"selection":{"reviewer":{"id":"MiniMax-M2","family":"minimax"},"reason":"different family"},"review":{"summary":"Missing migration.","suggestions":[]}},"error":null,"warnings":[]}"#,
    );
    let catalog = catalog.to_string_lossy().to_string();
    let (value, code) = run_headless_with_harn_and_env(
        &harn,
        &dir,
        &[
            "plan-review",
            "--file",
            "plan.md",
            "--title",
            "Auth flow",
            "--model",
            "fixture-fast-2026",
        ],
        &[("BURIN_PROVIDER_CATALOG", catalog.as_str())],
    );
    assert_eq!(code, 0, "{value}");
    assert_eq!(value["review"]["summary"], json!("Missing migration."));
    let argv = captured_argv(&dir);
    assert_harn_run_pipeline(&argv, "oneshot/review-markdown-plan.harn");
    let input = captured_input(&dir);
    assert_eq!(input["author_model"], json!("fixture-fast-2026"));
    assert_eq!(input["author_provider"], json!("mock"));
    assert_eq!(
        input["schema"]["required"],
        json!(["summary", "suggestions"])
    );
    // The review envelope (author model/provider, output schema, and target
    // pipeline) is asserted structurally above. The rendered prompt body — the
    // instruction preamble and the forwarded plan text — is owned and tested by
    // `oneshot/review-markdown-plan.harn`, so it is not re-pinned by substring
    // here; assert only that a prompt string is forwarded.
    assert!(
        input["prompt"].is_string(),
        "review prompt is forwarded: {input}"
    );
}

#[test]
fn path_metadata_set_forwards_structured_input() {
    let dir = tempdir();
    let (value, code) = run_headless(
        &dir,
        &dir,
        &[
            "path-metadata",
            "set",
            "src/foo.rs",
            "--namespace",
            "burin:enrichment",
            "--data",
            r#"{"k":1}"#,
            "--kind",
            "dir",
        ],
    );
    assert_eq!(code, 0);
    let argv = captured_argv(&dir);
    assert_harn_run_pipeline(&argv, "path-metadata/set.harn");
    let input = captured_input(&dir);
    assert_eq!(input["path"], json!("src/foo.rs"));
    assert_eq!(input["namespace"], json!("burin:enrichment"));
    assert_eq!(input["data"], json!({ "k": 1 }));
    assert_eq!(input["opts"], json!({ "kind": "dir" }));
    // forceJSON -> unwrapped data.
    assert_eq!(value, json!({ "ok": true, "marker": 7 }));
}

#[test]
fn subagents_list_forwards_status() {
    let dir = tempdir();
    run_headless(&dir, &dir, &["subagents", "list", "--status", "suspended"]);
    let argv = captured_argv(&dir);
    assert_harn_run_pipeline(&argv, "subagents/list.harn");
    let input = captured_input(&dir);
    assert_eq!(input["status"], json!("suspended"));
}

#[test]
fn subagents_list_rejects_a_status_the_pipeline_cannot_filter() {
    let dir = tempdir();
    let (_value, code) = run_headless(&dir, &dir, &["subagents", "list", "--status", "paused"]);
    assert_ne!(code, 0);
    assert!(
        captured_argv(&dir).is_empty(),
        "invalid status must not reach Harn"
    );
}

#[test]
fn subagents_stop_forwards_graceful_handoff_request() {
    let dir = tempdir();
    run_headless(
        &dir,
        &dir,
        &[
            "subagents",
            "stop",
            "wkr-middle",
            "--reason",
            "parent-takeover",
        ],
    );
    let argv = captured_argv(&dir);
    assert_harn_run_pipeline(&argv, "subagents/stop.harn");
    let input = captured_input(&dir);
    assert_eq!(input["handle"], json!("wkr-middle"));
    assert_eq!(input["graceful"], json!(true));
    assert_eq!(input["reason"], json!("parent-takeover"));
}

#[test]
fn subagents_stop_accepts_boolean_flags_before_handle() {
    let dir = tempdir();
    run_headless(&dir, &dir, &["subagents", "stop", "--hard", "wkr-middle"]);
    let argv = captured_argv(&dir);
    assert_harn_run_pipeline(&argv, "subagents/stop.harn");
    let input = captured_input(&dir);
    assert_eq!(input["handle"], json!("wkr-middle"));
    assert_eq!(input["graceful"], json!(false));
}

#[test]
fn subagents_resume_continues_transcript_by_default() {
    let dir = tempdir();
    run_headless(&dir, &dir, &["subagents", "resume", "wkr-middle"]);
    let argv = captured_argv(&dir);
    assert_harn_run_pipeline(&argv, "subagents/resume.harn");
    let input = captured_input(&dir);
    assert_eq!(input["handle"], json!("wkr-middle"));
    assert_eq!(input["continue_transcript"], json!(true));
}

#[test]
fn preflight_injects_pipeline_input_overlay() {
    let dir = tempdir();
    let (value, code) = run_headless(
        &dir,
        &dir,
        &[
            "preflight",
            "--model",
            "gemma3n",
            "--timeout",
            "42",
            "Review the repo",
        ],
    );
    assert_eq!(code, 0);
    let input = captured_input(&dir);
    // Matches `preflight.ts` -> `preflightPipelineInput`.
    assert_eq!(input["task"], json!("Review the repo"));
    assert_eq!(input["selected_model"], json!("gemma3n"));
    assert_eq!(input["timeout_seconds"], json!(42));
    assert_eq!(
        input["task_intent_classifier_enabled"],
        json!(false),
        "deterministic preflight must not dispatch a credential-bearing utility LLM call"
    );
    assert_eq!(value["action"], json!("preflight"));
    assert_eq!(value["workspace_service"]["state"], json!("not_running"));
    assert_eq!(value["workspace_service"]["ready"], json!(false));
    assert!(
        value["workspace_service"]["reason"]
            .as_str()
            .unwrap_or("")
            .contains("daemon state file"),
        "workspace service reason should be actionable: {value}"
    );
}

#[test]
fn preflight_semantic_failure_exits_nonzero() {
    let dir = tempdir();
    let harn = fake_harn(
        &dir,
        r#"{"schemaVersion":1,"ok":true,"data":"Preflight failed: missing task input.","error":null,"warnings":[]}"#,
    );
    let (value, code) = run_headless_with_harn(&harn, &dir, &["preflight", "--model", "gemma3n"]);
    assert_eq!(code, 1);
    assert_eq!(value["action"], json!("preflight"));
    assert_eq!(value["ok"], json!(false));
    assert_eq!(value["status"], json!("failed"));
    assert_eq!(
        value["error"],
        json!("Preflight failed: missing task input.")
    );
    assert_eq!(
        value["preflight_text"],
        json!("Preflight failed: missing task input.")
    );
}

#[test]
fn preflight_forwards_verify_command_for_lane_targets() {
    let dir = tempdir();
    let harn = fake_harn(&dir, &default_envelope());
    let (value, code) = run_headless_with_harn_and_env(
        &harn,
        &dir,
        &[
            "preflight",
            "--model",
            "gemma3n",
            "--timeout",
            "42",
            "Write parser tests",
        ],
        &[(
            "BURIN_VERIFY_COMMAND",
            "test -f tests/parser_extra_test.rs && cargo test parser_extra_test",
        )],
    );
    assert_eq!(code, 0);
    let input = captured_input(&dir);
    assert_eq!(input["task"], json!("Write parser tests"));
    assert_eq!(
        input["verify_command"],
        json!("test -f tests/parser_extra_test.rs && cargo test parser_extra_test")
    );
    assert_eq!(value["action"], json!("preflight"));
}

#[test]
fn preflight_injects_selected_provider_from_model_alias() {
    let dir = tempdir();
    let catalog = write_provider_catalog(&dir);
    let harn = fake_harn(&dir, &default_envelope());
    let catalog = catalog.to_string_lossy().to_string();
    let (value, code) = run_headless_with_harn_and_env(
        &harn,
        &dir,
        &[
            "preflight",
            "--model",
            "fixture-fast",
            "--timeout",
            "42",
            "Write parser tests",
        ],
        &[("BURIN_PROVIDER_CATALOG", catalog.as_str())],
    );
    assert_eq!(code, 0);
    let input = captured_input(&dir);
    assert_eq!(input["selected_model"], json!("fixture-fast"));
    assert_eq!(input["selected_provider"], json!("mock"));
    assert_eq!(input["selected_model_provider"], json!("mock"));
    assert_eq!(input["selected_tool_format"], json!("json"));
    assert_eq!(value["action"], json!("preflight"));
}

/// Without `--model`, the receipt answers from the same resolver the run
/// uses, so an ambient pin carries its catalog facts. Before bc#8894 this
/// branch hand-read `HARN_LLM_*` and `selected_tool_format` was never set.
#[test]
fn preflight_without_model_resolves_the_ambient_pin_through_the_catalog() {
    let dir = tempdir();
    let catalog = write_provider_catalog(&dir);
    let harn = fake_harn(&dir, &default_envelope());
    let catalog = catalog.to_string_lossy().to_string();
    let (value, code) = run_headless_with_harn_and_env(
        &harn,
        &dir,
        &["preflight", "--timeout", "42", "Write parser tests"],
        &[
            ("BURIN_PROVIDER_CATALOG", catalog.as_str()),
            ("HARN_LLM_PROVIDER", "mock"),
            ("HARN_LLM_MODEL", "fixture-fast-2026"),
        ],
    );
    assert_eq!(code, 0);
    let input = captured_input(&dir);
    assert_eq!(input["selected_provider"], json!("mock"));
    assert_eq!(input["selected_model_provider"], json!("mock"));
    assert_eq!(input["selected_tool_format"], json!("json"));
    assert_eq!(value["action"], json!("preflight"));
}

/// A provider-only half pin names no model. The resolver treats it as no pin,
/// and with no catalog default this fixture has nothing to fall back to, so
/// the receipt names no provider rather than one the run would not use.
#[test]
fn preflight_without_model_ignores_a_half_pin() {
    let dir = tempdir();
    let catalog = write_provider_catalog(&dir);
    let harn = fake_harn(&dir, &default_envelope());
    let catalog = catalog.to_string_lossy().to_string();
    let (value, code) = run_headless_with_harn_and_env(
        &harn,
        &dir,
        &["preflight", "--timeout", "42", "Write parser tests"],
        &[
            ("BURIN_PROVIDER_CATALOG", catalog.as_str()),
            ("HARN_LLM_PROVIDER", "mock"),
            // Blank, not absent: the helper can only set, and a blank value
            // is what the resolver treats as unset. This also keeps a model
            // pinned in the parent shell out of the child.
            ("HARN_LLM_MODEL", ""),
        ],
    );
    assert_eq!(code, 0);
    let input = captured_input(&dir);
    assert_eq!(input.get("selected_provider"), None);
    assert_eq!(input.get("selected_tool_format"), None);
    assert_eq!(value["action"], json!("preflight"));
}

#[test]
fn preflight_fails_before_harn_for_unreachable_catalog_local_provider() {
    let dir = tempdir();
    let catalog = write_local_provider_catalog(&dir);
    let harn = fake_harn(&dir, &default_envelope());
    let catalog = catalog.to_string_lossy().to_string();
    let (value, code) = run_headless_with_harn_and_env(
        &harn,
        &dir,
        &[
            "preflight",
            "--model",
            "fixture-local",
            "--timeout",
            "42",
            "Write parser tests",
        ],
        &[("BURIN_PROVIDER_CATALOG", catalog.as_str())],
    );
    assert_eq!(code, 1);
    assert_eq!(captured_argv(&dir), Vec::<String>::new());
    assert_eq!(value["action"], json!("preflight"));
    assert_eq!(value["ok"], json!(false));
    assert_eq!(value["status"], json!("failed"));
    assert_eq!(value["raw"], Value::Null);
    assert_eq!(value["workspace_service"]["state"], json!("not_running"));
    let error = value["error"].as_str().expect("error message");
    assert!(error.contains("Fixture Local provider endpoint"));
    assert!(error.contains("http://127.0.0.1:1"));
    assert!(error.contains("fixture-local-model"));
    assert!(error.contains("FIXTURE_LOCAL_BASE_URL"));
}

#[test]
fn preflight_model_only_local_provider_success_skips_harn() {
    let dir = tempdir();
    let catalog = write_local_provider_catalog(&dir);
    let harn = fake_harn(
        &dir,
        r#"{"schemaVersion":1,"ok":true,"data":"Preflight failed: should not run.","error":null,"warnings":[]}"#,
    );
    let base_url = fake_openai_models_server(&["fixture-local-model"]);
    let catalog = catalog.to_string_lossy().to_string();
    let (value, code) = run_headless_with_harn_and_env(
        &harn,
        &dir,
        &["preflight", "--model", "fixture-local"],
        &[
            ("BURIN_PROVIDER_CATALOG", catalog.as_str()),
            ("FIXTURE_LOCAL_BASE_URL", base_url.as_str()),
        ],
    );
    assert_eq!(code, 0, "{value}");
    assert_eq!(captured_argv(&dir), Vec::<String>::new());
    assert_eq!(value["action"], json!("preflight"));
    assert_eq!(value["ok"], json!(true));
    assert_eq!(value["status"], json!("passed"));
    assert_eq!(value["raw"], Value::Null);
    // preflight_text is human-facing narration derived from the typed status
    // fields asserted above; assert it is forwarded as a string rather than
    // pinning wording.
    assert!(
        value["preflight_text"].is_string(),
        "preflight text is forwarded: {value}"
    );
}

#[test]
fn preflight_merges_eval_pipeline_input_overlay() {
    let dir = tempdir();
    let harn = fake_harn(&dir, &default_envelope());
    let (value, code) = run_headless_with_harn_and_env(
        &harn,
        &dir,
        &[
            "preflight",
            "--model",
            "gemma3n",
            "--timeout",
            "42",
            "Write parser tests",
        ],
        &[(
            "BURIN_PREFLIGHT_PIPELINE_INPUT_JSON",
            r#"{"required_output_paths":["tests/parser_extra_test.rs"],"expected_output_paths":["tests/parser_extra_test.rs"],"eval_name":"parser-test","verify_command":"hardened verify","selected_provider":"launcher","selected_model_provider":"launcher"}"#,
        )],
    );
    assert_eq!(code, 0);
    let input = captured_input(&dir);
    assert_eq!(input["task"], json!("Write parser tests"));
    assert_eq!(input["selected_model"], json!("gemma3n"));
    assert_eq!(input["timeout_seconds"], json!(42));
    assert_eq!(
        input["required_output_paths"],
        json!(["tests/parser_extra_test.rs"])
    );
    assert_eq!(input["verify_command"], json!("hardened verify"));
    assert_eq!(input["eval_name"], json!("parser-test"));
    assert_eq!(input["selected_provider"], json!("launcher"));
    assert_eq!(input["selected_model_provider"], json!("launcher"));
    assert_eq!(value["action"], json!("preflight"));
}

// ---- native-backed parity --------------------------------------------------

#[test]
fn persona_runs_harn_directly_with_forced_json() {
    let dir = tempdir();
    let (value, code) = run_headless(&dir, &dir, &["persona", "list"]);
    let argv = captured_argv(&dir);
    // Native: `harn persona list --json` (no `run` wrapper).
    assert_eq!(argv, ["persona", "list", "--json"]);
    assert_eq!(value, json!({ "ok": true, "marker": 7 }));
    assert_eq!(code, 0);
}

#[test]
fn agents_routes_through_persona() {
    let dir = tempdir();
    run_headless(&dir, &dir, &["agents", "list"]);
    assert_eq!(captured_argv(&dir), ["persona", "list", "--json"]);
}

#[test]
fn merge_captain_sweep_rewrites_to_run_once() {
    let dir = tempdir();
    run_internal_captain(&dir, "sweep", true);
    // Native, no forceJSON.
    assert_eq!(captured_argv(&dir), ["merge-captain", "run", "--once"]);
}

#[test]
fn merge_captain_retired_status_routes_to_native_help() {
    let dir = tempdir();
    run_internal_captain(&dir, "status", true);
    // Native, no forceJSON. Retired local aliases must not delegate to
    // unsupported Harn subcommands.
    assert_eq!(captured_argv(&dir), ["merge-captain", "help"]);
}

#[test]
fn merge_captain_retired_plan_routes_to_native_help() {
    let dir = tempdir();
    run_internal_captain(&dir, "plan", true);
    // Native, no forceJSON. Retired local aliases must not delegate to
    // unsupported Harn subcommands.
    assert_eq!(captured_argv(&dir), ["merge-captain", "help"]);
}

fn run_internal_captain(dir: &Path, action: &str, enabled: bool) -> (Value, i32) {
    let flags = dir.join("flags.local.json");
    fs::write(&flags, json!({"launch.mergeCaptain": enabled}).to_string())
        .expect("write explicit internal visibility");
    let absent_cache = dir.join("absent-flags-cache");
    let harn = fake_harn(dir, &default_envelope());
    let result = run_headless_with_harn_and_env(
        &harn,
        dir,
        &["merge-captain", action],
        &[
            (
                "BURIN_FLAGS_FILE",
                absent_cache.to_str().expect("cache path"),
            ),
            (
                "BURIN_FLAGS_LOCAL_FILE",
                flags.to_str().expect("flags path"),
            ),
        ],
    );
    if enabled {
        assert_eq!(result.1, 0, "internal dogfood dispatch: {}", result.0);
        assert!(
            dir.join("capture.txt").exists(),
            "native worker was not reached"
        );
    }
    result
}

#[test]
fn merge_captain_release_default_refuses_before_native_dispatch() {
    for action in ["sweep", "status", "plan"] {
        let dir = tempdir();
        let (value, code) = run_internal_captain(&dir, action, false);
        assert_ne!(code, 0, "{action}: {value}");
        assert!(
            !dir.join("capture.txt").exists(),
            "native worker was reached"
        );
        assert_eq!(
            value["error"],
            "error: merge-captain is not enabled in this build",
        );
    }
}

#[test]
fn repl_runs_harn_repl_directly() {
    let dir = tempdir();
    let (value, _code) = run_headless(&dir, &dir, &["repl"]);
    // Native, no forceJSON -> stdout parsed directly as JSON.
    assert_eq!(captured_argv(&dir), ["repl"]);
    assert_eq!(value["ok"], json!(true));
}

#[test]
fn repl_rejects_a_nonexistent_status_action() {
    let dir = tempdir();
    let (_value, code) = run_headless(&dir, &dir, &["repl", "status"]);
    assert_ne!(code, 0);
    assert!(
        captured_argv(&dir).is_empty(),
        "invalid action must not reach Harn"
    );
}

// ---- self-contained pipeline parity (status / diagnose) --------------------

#[test]
fn status_runs_health_status_pipeline_without_json() {
    let dir = tempdir();
    run_headless(&dir, &dir, &["status"]);
    let argv = captured_argv(&dir);
    assert_harn_run_pipeline(&argv, "health/status.harn");
    // status is a plain delegator: no --json appended.
    assert!(!argv.contains(&"--json".to_string()));
}

#[test]
fn diagnose_forces_json() {
    let dir = tempdir();
    let (value, _code) = run_headless(&dir, &dir, &["diagnose"]);
    let argv = captured_argv(&dir);
    assert_harn_run_pipeline(&argv, "health/diagnose.harn");
    assert!(argv.contains(&"--json".to_string()));
    assert_eq!(value, json!({ "ok": true, "marker": 7 }));
}
