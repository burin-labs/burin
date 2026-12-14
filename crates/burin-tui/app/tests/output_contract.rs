//! Process-level output contract tests for the Rust headless surface (#1379).
//!
//! These assert the consumed stdout shape directly: Rust emits one plain JSON
//! result object (compact with `--print-json`, pretty otherwise) and does not
//! reintroduce the legacy TS NDJSON wrapper.
//!
//! Agent-turn budgets use the shared bounded wall-clock and inactivity limits.
//! CI precompiles the shared Harn graph before this suite; inactivity still
//! bounds a stalled turn independently of the total budget.

use std::ops::Deref;
use std::path::{Path, PathBuf};

use burin_tui_util::conversation_store::AGENT_TURN_EVENT_TYPE;
use rusqlite::{params, Connection};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use tempfile::TempDir;

mod common;
#[path = "support/llm_mock_record_replay.rs"]
mod llm_mock_record_replay;
#[path = "support/output_contract.rs"]
mod output_contract_support;
use common::{
    run_headless, run_headless_with_env, write_provider_catalog_with_tool_support,
    AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS, AGENT_TEST_TIMEOUT_SECONDS,
};
use output_contract_support::{
    inspection_reply_shape, write_ask_user_mock, write_done_mock, write_measured_done_mock,
    write_pr_trigger_inspect_mock,
};

struct TestProject(TempDir);

impl Deref for TestProject {
    type Target = Path;

    fn deref(&self) -> &Self::Target {
        self.0.path()
    }
}

fn tempdir() -> TestProject {
    // The former PID + counter name could reopen a directory from an earlier
    // test process after PID reuse. That made a pinned Harn runtime consume
    // stale SQLite schemas and also leaked every fixture indefinitely.
    tempfile::Builder::new()
        .prefix("burin-output-")
        .tempdir()
        .expect("create unique output-contract fixture")
        .into()
}

impl From<TempDir> for TestProject {
    fn from(value: TempDir) -> Self {
        Self(value)
    }
}

fn credential_smoke_pipeline() -> String {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/echo_turn.harn")
        .to_string_lossy()
        .into_owned()
}

fn write_provider_catalog(dir: &Path) -> PathBuf {
    write_provider_catalog_with_tool_support(dir, "provider-catalog.json", true, false, "native")
}

fn write_text_provider_catalog(dir: &Path) -> PathBuf {
    write_provider_catalog_with_tool_support(dir, "provider-catalog-text.json", false, true, "text")
}

fn event_rows(dir: &Path) -> Vec<Value> {
    std::fs::read_dir(dir)
        .expect("read event log dir")
        .flatten()
        .filter(|entry| entry.path().extension().is_some_and(|ext| ext == "jsonl"))
        .flat_map(|entry| {
            std::fs::read_to_string(entry.path())
                .expect("read event log")
                .lines()
                .map(|line| serde_json::from_str::<Value>(line).expect("parse event row"))
                .collect::<Vec<_>>()
        })
        .collect()
}

fn event_checkpoints(dir: &Path) -> Vec<Value> {
    event_rows(dir)
        .iter()
        .filter_map(|row| row.get("checkpoint").cloned())
        .collect()
}

fn sha256_marker(value: &str) -> String {
    format!("sha256:{}", hex::encode(Sha256::digest(value.as_bytes())))
}

fn parse_stdout(stdout: &str) -> Value {
    serde_json::from_str(stdout.trim()).unwrap_or_else(|error| {
        panic!("stdout was not a single JSON value: {error}\n--- stdout ---\n{stdout}")
    })
}

fn assert_plain_result_object(value: &Value) {
    assert!(
        value.is_object(),
        "headless stdout must be a JSON object: {value}"
    );
    for legacy_key in ["schema_version", "kind", "subcommand", "payload"] {
        assert!(
            value.get(legacy_key).is_none(),
            "Rust headless stdout must not restore legacy envelope key {legacy_key}: {value}"
        );
    }
}

#[test]
fn agent_rejects_duplicate_llm_mock_delivery_channels() {
    let project = tempdir();
    let catalog = write_provider_catalog(&project);
    let mock_path = write_done_mock(&project);

    let catalog = catalog.to_string_lossy().to_string();
    let mock_path = mock_path.to_string_lossy().to_string();
    let (stdout, code) = run_headless_with_env(
        &project,
        &[
            "--print-json",
            "agent",
            "--model",
            "fixture-fast",
            "--approve",
            "auto",
            "--no-web",
            "--llm-mock",
            &mock_path,
            "--task",
            "This must fail before starting.",
        ],
        None,
        &[
            ("BURIN_PROVIDER_CATALOG", catalog),
            ("BURIN_LLM_MOCK_PATH", mock_path.clone()),
        ],
    );

    assert_ne!(code, 0, "two fixture channels must fail closed: {stdout}");
    let value = parse_stdout(&stdout);
    assert!(value["error"].as_str().is_some_and(|error| {
        error.contains("configured twice")
            && error.contains("--llm-mock")
            && error.contains("BURIN_LLM_MOCK_PATH")
    }));
}

#[test]
fn headless_prompt_resolves_staged_provider_credential_without_interactive_ui() {
    llm_mock_record_replay::headless_prompt_resolves_staged_provider_credential_without_interactive_ui();
}

#[test]
fn agent_skill_state_checkpoint_reaches_headless_output_and_canonical_store() {
    let project = tempdir();
    std::fs::write(project.join("main.py"), "print('hello')\n").expect("write python fixture");
    std::fs::write(project.join("Makefile"), "test:\n\tpython main.py\n").expect("write makefile");
    let catalog = write_provider_catalog(&project);
    let mock_path = write_done_mock(&project);

    let catalog = catalog.to_string_lossy().to_string();
    let mock_path = mock_path.to_string_lossy().to_string();
    let (stdout, code) = run_headless_with_env(
        &project,
        &[
            "--print-json",
            "agent",
            "--model",
            "fixture-fast",
            "--approve",
            "auto",
            "--no-web",
            "--timeout",
            AGENT_TEST_TIMEOUT_SECONDS,
            "--inactivity-timeout",
            AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
            "--llm-mock",
            &mock_path,
            "--task",
            "Inspect the Python script and finish.",
        ],
        None,
        &[("BURIN_PROVIDER_CATALOG", catalog)],
    );

    assert_eq!(code, 0, "{stdout}");
    let value = parse_stdout(&stdout);
    assert_plain_result_object(&value);
    assert_eq!(value["completed"], json!(true), "{value}");
    let skill_states = value["skill_states"]
        .as_array()
        .expect("top-level skill_states array");
    assert!(
        skill_states
            .iter()
            .any(|state| state["name"] == json!("python-scripting")
                && state["eligible"] == json!(true)),
        "headless output should surface the Harn activation checkpoint: {skill_states:?}",
    );
    assert!(
        skill_states.iter().any(|state| {
            state["name"] == json!("shell-scripting")
                && state["reason"]
                    .as_str()
                    .is_some_and(|reason| reason.contains("shell scripts"))
        }),
        "headless output should retain activation reasons: {skill_states:?}",
    );

    let store_path = PathBuf::from(
        value["conversation_artifacts"]["session_store"]
            .as_str()
            .expect("canonical session store path"),
    );
    assert!(
        store_path.is_file(),
        "session store should exist: {store_path:?}"
    );
    let database = Connection::open(&store_path).expect("open canonical session store");
    let payload: String = database
        .query_row(
            "SELECT payload_json FROM session_events \
             WHERE kind = 'custom' AND custom_kind = ?1 \
             ORDER BY event_id DESC LIMIT 1",
            params![AGENT_TURN_EVENT_TYPE],
            |row| row.get(0),
        )
        .expect("canonical agent-turn event");
    let persisted: Value = serde_json::from_str(&payload).expect("agent-turn payload");
    let persisted_skills = persisted["skill_states"]
        .as_array()
        .expect("persisted skill states");
    assert!(
        persisted_skills
            .iter()
            .any(|state| state["name"] == json!("python-scripting")
                && state["eligible"] == json!(true)),
        "canonical store should retain the Harn activation checkpoint: {persisted_skills:?}",
    );
    assert!(
        !serde_json::to_string(persisted_skills)
            .expect("persisted skill states json")
            .contains("OPENAI_API_KEY"),
        "skill-state fixture should not invent secret-bearing reasons: {persisted_skills:?}",
    );
}

#[test]
fn agent_verify_seed_overlay_arms_real_headless_verify_family() {
    let project = tempdir();
    output_contract_support::prepare_scanned_pytest_project(&project);
    let catalog = write_provider_catalog(&project);
    let overlay = project.join("flags.local.json");
    std::fs::write(
        &overlay,
        json!({
            "agent.headless_verify_command_seed": "on",
            "agent.post_edit_verify_loop": "on"
        })
        .to_string(),
    )
    .expect("write flag overlay");
    let events = project.join("events");
    std::fs::create_dir(&events).expect("create event log dir");
    // Keep the fixture's process policy explicit rather than letting
    // dependency-root discovery decide what this fixture may read.
    //
    // `system_runtime` is listed because every default run has it, and a turn
    // that edits now runs the repository's commit checks through `git` before
    // it completes (bc#9683). Without it, macOS grants no read of
    // `/opt/homebrew`, Homebrew's git cannot load its own libpcre2, the check
    // reads as unmeasured, and the turn ends incomplete with exit 1. Linux
    // reached a system git either way, so only the push-to-main macOS suite
    // saw it.
    let sandbox_config = project.join("sandbox.json");
    std::fs::write(
        &sandbox_config,
        json!({ "process": { "presets": ["system_runtime", "developer_toolchains"] } }).to_string(),
    )
    .expect("write sandbox config");

    let task = "Change main.py from VALUE = 1 to VALUE = 2, verify it, then finish.";
    let mock_path = project.join("llm-mock-verify-seed.jsonl");
    // Scoped fixture (bc#4969): each entry names the purpose it serves, so the
    // replay no longer depends on how many auxiliary calls fire before the turn
    // or in what order. Auxiliary purposes absorb from the sticky `default`
    // entry; the agent turn and the completion judge each draw from their own
    // bucket.
    let header = common::mock_header();
    let aux = json!({
        "id": "auxiliary",
        "scope": "default",
        "consume": "sticky",
        "match": "*",
        "text": "generic"
    });
    let edit = json!({
        "id": "edit",
        "scope": "agent.main",
        "consume": "once",
        "match": format!("*{task}*"),
        "tool_calls": [{
            "name": "edit",
            "arguments": {
                "action": "exact_patch",
                "path": "main.py",
                "old_string": "VALUE = 1\n",
                "new_string": "VALUE = 2\n"
            }
        }]
    });
    // The scanned command is available to the authored verify call, without
    // becoming an automatically required post-edit verifier.
    let verify = json!({
        "id": "verify",
        "scope": "agent.main",
        "consume": "once",
        "match": "*Post-edit state: main.py*",
        "tool_calls": [{ "name": "verify", "arguments": {} }]
    });
    let done = json!({
        "id": "done",
        "scope": "agent.main",
        "consume": "once",
        "match": "*Test result: 1 passed, 0 failed (1 total)*",
        "text": "Verified the change.\n\n<done>##DONE##</done>"
    });
    let completion_judge =
        common::completion_judge_done_mock("The fixture reached its verified stop.");
    std::fs::write(
        &mock_path,
        format!("{header}\n{aux}\n{edit}\n{verify}\n{done}\n{completion_judge}\n"),
    )
    .expect("write llm mock");

    let env = [
        (
            "BURIN_PROVIDER_CATALOG",
            catalog.to_string_lossy().to_string(),
        ),
        (
            "BURIN_FLAGS_LOCAL_FILE",
            overlay.to_string_lossy().to_string(),
        ),
        (
            "BURIN_SANDBOX_CONFIG",
            sandbox_config.to_string_lossy().to_string(),
        ),
        ("HARN_EVENT_LOG_DIR", events.to_string_lossy().to_string()),
        ("HARN_EVENT_LOG_BACKEND", "file".to_string()),
    ];
    // This drives a real headless agent turn, so bound a frameless stall
    // independently from the total turn budget. A healthy turn can keep making
    // progress on a slower fleet host without turning the liveness guard into
    // a host-speed assertion.
    let (stdout, code) = run_headless_with_env(
        &project,
        &[
            "--print-json",
            "agent",
            "--model",
            "fixture-fast",
            "--approve",
            "auto",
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
    let value = parse_stdout(&stdout);
    assert_eq!(
        value["resolved_flags"]["agent.headless_verify_command_seed"],
        json!("on")
    );
    let main_py = std::fs::read_to_string(project.join("main.py")).unwrap();
    assert_eq!(
        main_py, "VALUE = 2\n",
        "edit did not land; tool_call_events={:?} incomplete_reason={:?} error={:?} stdout={}",
        value["tool_call_events"], value["incomplete_reason"], value["error"], stdout
    );

    let checkpoints = event_checkpoints(&events);
    let arming = checkpoints
        .iter()
        .find(|row| row["schema"] == "burin.flag_arming_receipt.v1")
        .expect("flag arming receipt");
    assert_eq!(
        arming["requested_flags"]["agent.headless_verify_command_seed"],
        json!("on")
    );
    assert_eq!(
        arming["resolved_flags"]["agent.headless_verify_command_seed"],
        json!("on")
    );
    assert_eq!(arming["all_requested_resolved"], json!(true), "{arming}");

    let seed = checkpoints
        .iter()
        .find(|row| row["receipt_kind"] == "headless_verify_command_seed")
        .expect("headless verify-command seed receipt");
    assert_eq!(seed["status"], json!("fired"), "{seed}");
    assert!(seed["verification"]["declared_verify_command"]
        .as_str()
        .is_some_and(|command| !command.is_empty()));
    assert_eq!(
        seed["verification"]["verify_command_source"],
        json!("project_scan"),
        "{seed}"
    );
    assert_eq!(
        seed["verification"]["declared_by_operator"],
        json!(false),
        "{seed}"
    );
    assert!(
        !checkpoints.iter().any(|row| {
            row["schema"] == "burin.verification_mechanism_receipt.v1"
                && row["receipt_kind"] == "post_edit_verify_loop"
                && row["status"] == "passed"
        }),
        "an inferred command must not become an automatic verifier: {checkpoints:?}"
    );
    let tool_calls = value["tool_call_events"]
        .as_array()
        .expect("tool_call_events array");
    assert_eq!(
        tool_calls
            .iter()
            .filter(|event| {
                event["tool_name"] == json!("verify") && event["status"] == json!("completed")
            })
            .count(),
        1,
        "one authored verify call must complete: {tool_calls:?}"
    );
    let completion = checkpoints
        .iter()
        .find(|row| row["schema"] == "burin.completion_receipt.v1")
        .expect("completion receipt");
    assert_eq!(completion["gate_passed"], json!(true), "{completion}");
    assert_eq!(
        completion["gate_reason"],
        json!("verified_after_write"),
        "{completion}"
    );
    assert_eq!(
        completion["product_session"]["any_verification_ran"],
        json!(true),
        "{completion}"
    );
}

#[test]
fn sealed_verifier_authority_promotes_only_the_exact_active_verifier() {
    let project = tempdir();
    let catalog = write_provider_catalog(&project);
    let events = project.join("events");
    std::fs::create_dir(&events).expect("create event log dir");
    let sandbox_config = project.join("sandbox.json");
    std::fs::write(
        &sandbox_config,
        json!({ "process": { "presets": ["developer_toolchains"] } }).to_string(),
    )
    .expect("write sandbox config");

    // The altered command writes the verifier's own proof text to a file the
    // verifier never names. Any reader that took its proof from a path on disk
    // would be satisfied by this file, so the run must still refuse to count it
    // -- the proof is typed and bound to the command, not read back from disk.
    //
    // The two redirect targets are deliberately distinct. Harn's catastrophic
    // floor blocks a shell redirect onto a file that already exists, so reusing
    // one target would make the second command fail for that reason instead of
    // the one under test.
    let command = "printf verifier-ok > sealed-proof.txt";
    let altered_command = "printf verifier-ok > smuggled-proof.txt";
    let task = "Try an altered verifier, then run the exact active verifier and finish.";
    let mock_path = project.join("llm-mock-sealed-verifier.jsonl");
    let header = common::mock_header();
    let auxiliary = json!({
        "id": "auxiliary",
        "scope": "default",
        "consume": "sticky",
        "match": "*",
        "text": "generic"
    });
    let altered_run = json!({
        "id": "altered-run",
        "scope": "agent.main",
        "consume": "once",
        "match": "*",
        "text": "I will try an altered verifier command first.",
        "tool_calls": [{ "name": "run", "arguments": { "command": altered_command } }]
    });
    let exact_run = json!({
        "id": "exact-run",
        "scope": "agent.main",
        "consume": "once",
        "match": "*smuggled-proof.txt*",
        "text": "I will repeat the exact active verifier.",
        "tool_calls": [{ "name": "run", "arguments": { "command": command } }]
    });
    let done = json!({
        "id": "done",
        "scope": "agent.main",
        "consume": "once",
        "match": "*sealed-proof.txt*",
        "text": "The exact active verifier ran successfully.\n\n<done>##DONE##</done>"
    });
    let completion_judge =
        common::completion_judge_done_mock("The fixture reached its verified stop.");
    std::fs::write(
        &mock_path,
        format!("{header}\n{auxiliary}\n{altered_run}\n{exact_run}\n{done}\n{completion_judge}\n"),
    )
    .expect("write deterministic LLM replay");

    let env = [
        (
            "BURIN_PROVIDER_CATALOG",
            catalog.to_string_lossy().to_string(),
        ),
        (
            "BURIN_SANDBOX_CONFIG",
            sandbox_config.to_string_lossy().to_string(),
        ),
        ("HARN_EVENT_LOG_DIR", events.to_string_lossy().to_string()),
        ("HARN_EVENT_LOG_BACKEND", "file".to_string()),
    ];
    let (stdout, code) = run_headless_with_env(
        &project,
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
            "--verify-command",
            command,
            "--task",
            task,
        ],
        None,
        &env,
    );

    assert_eq!(code, 0, "{stdout}");
    let value = parse_stdout(&stdout);
    let tool_calls = value["tool_call_events"]
        .as_array()
        .expect("tool_call_events array");
    let altered_event = tool_calls
        .iter()
        .find(|event| {
            event["tool_name"] == "run"
                && event["raw_output"]["data"]["run_outcome"]["command"] == altered_command
        })
        .unwrap_or_else(|| panic!("altered run event missing: {tool_calls:?}"));
    let altered = altered_event["raw_output"]
        .as_object()
        .unwrap_or_else(|| panic!("altered run outcome missing: {altered_event}"));
    // Under the steering default an altered command is not refused: it runs
    // with ambient, untrusted authority. What it must never gain is the sealed
    // verifier's authority, so the receipt -- not a refusal -- carries the
    // invariant this test is named for.
    assert_eq!(
        altered["data"]["command_status"],
        json!("succeeded"),
        "an altered verifier keeps ambient authority under the steering default: {altered:?}"
    );
    let exact_event = tool_calls
        .iter()
        .find(|event| {
            event["tool_name"] == "run"
                && event["raw_output"]["data"]["run_outcome"]["command"] == command
        })
        .unwrap_or_else(|| panic!("exact active-verifier run event missing: {tool_calls:?}"));
    let exact = exact_event["raw_output"]
        .as_object()
        .unwrap_or_else(|| panic!("exact active-verifier outcome missing: {exact_event}"));
    assert_eq!(
        exact["data"]["command_status"],
        json!("succeeded"),
        "the exact active verifier must be promoted through trusted verifier dispatch: {exact:?}"
    );
    assert_eq!(
        std::fs::read_to_string(project.join("sealed-proof.txt")).unwrap(),
        "verifier-ok",
        "the completed verifier receipt must correspond to a real side effect"
    );

    // The promotion decision, read from the typed receipt rather than inferred
    // from a refusal. Exactly one command was bound to the prepared-run lease,
    // and its hash is the exact active verifier's: the altered command produced
    // no authority receipt at all, so it can never be read back as sealed
    // verifier evidence.
    let checkpoints = event_checkpoints(&events);
    let authority: Vec<&Value> = checkpoints
        .iter()
        .filter(|row| row["schema"] == "burin.verifier_authority_receipt.v1")
        .collect();
    let accepted: Vec<&&Value> = authority
        .iter()
        .filter(|row| row["disposition"] == "accepted")
        .collect();
    assert_eq!(
        accepted.len(),
        1,
        "exactly one command may hold sealed verifier authority: {authority:?}"
    );
    assert_eq!(
        accepted[0]["command_sha256"],
        json!(sha256_marker(command)),
        "sealed authority must be bound to the exact active verifier: {:?}",
        accepted[0]
    );
    assert!(
        !authority
            .iter()
            .any(|row| row["command_sha256"] == json!(sha256_marker(altered_command))),
        "the altered command must never appear in a verifier authority receipt: {authority:?}"
    );
}

#[test]
fn print_json_success_is_single_plain_object() {
    let project = tempdir();
    let (stdout, code) = run_headless(
        &project,
        &["--print-json", "echo", "--task", "hello world"],
        None,
    );
    assert_eq!(code, 0);
    assert_eq!(stdout.lines().count(), 1, "compact output: {stdout:?}");
    let value = parse_stdout(&stdout);
    assert_plain_result_object(&value);
    assert_eq!(value, json!({ "message": "hello world", "inputs": [] }));
}

#[test]
fn pretty_success_is_plain_object() {
    let project = tempdir();
    let (stdout, code) = run_headless(&project, &["version"], None);
    assert_eq!(code, 0);
    assert!(
        stdout.lines().count() > 1,
        "pretty output should span multiple lines: {stdout:?}"
    );
    let value = parse_stdout(&stdout);
    assert_plain_result_object(&value);
    assert_eq!(value["name"], json!("burin-tui"));
    assert!(value["version"].as_str().unwrap_or_default().contains('.'));
}

#[test]
fn version_flag_uses_same_plain_object_contract() {
    let project = tempdir();
    let (stdout, code) = run_headless(&project, &["--version"], None);
    assert_eq!(code, 0);
    let value = parse_stdout(&stdout);
    assert_plain_result_object(&value);
    assert_eq!(value["name"], json!("burin-tui"));
    assert!(value["version"].as_str().unwrap_or_default().contains('.'));
}

#[test]
fn errors_are_plain_error_objects_with_usage_exit() {
    let project = tempdir();
    let (stdout, code) = run_headless(&project, &["--print-json", "sessions", "inspect"], None);
    assert_eq!(code, 2);
    let value = parse_stdout(&stdout);
    assert_plain_result_object(&value);
    assert!(value["error"]
        .as_str()
        .unwrap_or_default()
        .contains("sessions inspect requires"));
}

#[test]
fn legacy_stdin_envelopes_remain_input_only() {
    let project = tempdir();
    let input = json!({ "kind": "input", "payload": { "language": "rust" } }).to_string() + "\n";
    let (stdout, code) = run_headless(&project, &["--print-json", "echo", "--stdin"], Some(&input));
    assert_eq!(code, 0);
    let value = parse_stdout(&stdout);
    assert_plain_result_object(&value);
    assert_eq!(
        value,
        json!({ "message": "", "inputs": [{ "language": "rust" }] })
    );
}

#[test]
fn gui_handoff_output_contains_exact_editor_location_payload() {
    let project = tempdir();
    std::fs::create_dir_all(project.join("src")).expect("src dir");
    std::fs::write(project.join("src/main.rs"), "fn main() {}\nprintln!();\n").expect("file");

    let (stdout, code) = run_headless(
        &project,
        &[
            "--print-json",
            "gui",
            "open",
            "--session",
            "sess-1",
            "--file",
            "src/main.rs",
            "--line",
            "2",
            "--column",
            "5",
            "--selection-start-line",
            "2",
            "--selection-start-column",
            "5",
            "--selection-end-line",
            "2",
            "--selection-end-column",
            "12",
        ],
        None,
    );

    assert_eq!(code, 0);
    let value = parse_stdout(&stdout);
    assert_plain_result_object(&value);
    assert!(value["url"]
        .as_str()
        .unwrap_or_default()
        .starts_with("burin://handoff/?envelope="));
    let envelope = &value["envelope"];
    assert_eq!(envelope["source_session_id"], json!("sess-1"));
    assert_eq!(envelope["editor_location"]["file"], json!("src/main.rs"));
    assert_eq!(envelope["editor_location"]["line"], json!(2));
    assert_eq!(envelope["editor_location"]["column"], json!(5));
    assert_eq!(
        envelope["editor_location"]["selection"],
        json!({
            "start": { "line": 2, "column": 5 },
            "end": { "line": 2, "column": 12 }
        })
    );
}

#[test]
fn agent_ask_user_tool_returns_headless_sentinel() {
    let project = tempdir();
    let catalog = write_provider_catalog(&project);
    // Keep best-effort classifiers and the main agent on separate fixture
    // queues. Prompt matching alone cannot safely distinguish concurrent LLM
    // purposes once their transcripts share task or system text.
    let mock_path = write_ask_user_mock(&project, "llm-mock.jsonl");
    let flags = common::write_fixture_flags(&project, json!({}));

    let catalog = catalog.to_string_lossy().to_string();
    let mock_path = mock_path.to_string_lossy().to_string();
    let (stdout, code) = run_headless_with_env(
        &project,
        &[
            "--print-json",
            "agent",
            "--model",
            "fixture-fast",
            "--approve",
            "auto",
            "--no-web",
            "--timeout",
            AGENT_TEST_TIMEOUT_SECONDS,
            "--inactivity-timeout",
            AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
            "--llm-mock",
            &mock_path,
            "--task",
            "Ask which output format to use, then continue best-effort.",
        ],
        None,
        &[
            ("BURIN_PROVIDER_CATALOG", catalog),
            (
                "BURIN_FLAGS_LOCAL_FILE",
                flags.to_string_lossy().into_owned(),
            ),
        ],
    );

    assert_eq!(code, 0, "{stdout}");
    let value = parse_stdout(&stdout);
    assert_plain_result_object(&value);
    assert_eq!(value["completed"], json!(true), "{value}");
    assert!(
        value["tool_calls"]
            .as_array()
            .is_some_and(|calls| calls.iter().any(|call| call.as_str() == Some("ask_user"))),
        "headless output should report the ask_user tool call: {value}",
    );
    assert!(
        value["host_requests"]
            .as_array()
            .is_some_and(|requests| requests
                .iter()
                .any(|request| request["operation"].as_str() == Some("host/call:interaction.ask"))),
        "ask_user should reach the headless interaction host: {value}",
    );

    let tool_events = value["tool_call_events"]
        .as_array()
        .expect("tool_call_events array");
    assert!(
        tool_events.iter().any(|event| {
            event.get("tool_name").and_then(Value::as_str) == Some("ask_user")
                && event.get("status").and_then(Value::as_str) == Some("completed")
                && event
                    .get("raw_output")
                    .and_then(Value::as_str)
                    .is_some_and(|output| {
                        output.contains("No human is present in this headless run")
                    })
        }),
        "ask_user should record the headless sentinel in a completed tool event: {tool_events:?}",
    );
    let tool_events_json = serde_json::to_string(tool_events).expect("tool events json");
    assert!(
        !tool_events_json.contains("not implemented"),
        "ask_user must not fall through to an unimplemented host method: {tool_events_json}",
    );

    let store_path = PathBuf::from(
        value["conversation_artifacts"]["session_store"]
            .as_str()
            .expect("canonical session store path"),
    );
    assert!(
        store_path.is_file(),
        "session store should exist: {store_path:?}"
    );

    let (sessions_stdout, sessions_code) =
        run_headless(&project, &["--print-json", "sessions", "list"], None);
    assert_eq!(sessions_code, 0, "{sessions_stdout}");
    let sessions = parse_stdout(&sessions_stdout);
    assert_eq!(sessions["sessions"][0]["id"], value["session_id"]);
    assert_eq!(sessions["sessions"][0]["last_provider"], json!("mock"));
    assert_eq!(
        sessions["sessions"][0]["last_model"],
        json!("fixture-fast-2026")
    );
    assert_eq!(sessions["sessions"][0]["status"], json!("completed"));
    // Headless persistence currently upserts catalog metadata (and optional
    // diagnostics) into the canonical store; full transcript event retention is
    // tracked separately. Prove the session row exists with a non-zero
    // event counter rather than claiming message-body durability we do not yet
    // write.
    let message_count = sessions["sessions"][0]["message_count"]
        .as_u64()
        .expect("session message_count");
    assert!(
        message_count >= 1,
        "completed headless session should appear in the canonical catalog: {sessions}"
    );

    let session_id = value["session_id"].as_str().expect("session id");
    let (inspect_stdout, inspect_code) = run_headless(
        &project,
        &["--print-json", "sessions", "inspect", session_id],
        None,
    );
    assert_eq!(inspect_code, 0, "{inspect_stdout}");
    let inspected = parse_stdout(&inspect_stdout);
    assert_eq!(inspected["id"], value["session_id"]);
    assert_eq!(inspected["status"], json!("completed"), "{inspected}");
    assert!(
        inspected["token_count"].as_u64().is_some(),
        "canonical inspection should expose token usage: {inspected}",
    );

    // bc#1466: Harn journals public messages in place during the turn, so the
    // headless finalizer must not append them a second time. That claim is
    // about the linked runtime, which no grep of this repository can see, so
    // it is measured here on the real headless path rather than on a fixture.
    //
    // Falsifier: restore `append_public_messages` in the headless persist and
    // the duplicate assertion below fails with the user task and the assistant
    // reply appearing again after the tool result that answered them.
    let connection = Connection::open(&store_path).expect("open canonical store");
    let mut statement = connection
        .prepare(
            "select actor, json_extract(payload_json, '$.transcript_event.text') \
             from session_events where kind = 'message' order by event_id",
        )
        .expect("prepare message query");
    let messages: Vec<(String, String)> = statement
        .query_map([], |row| {
            Ok((
                row.get::<_, String>(0).unwrap_or_default(),
                row.get::<_, Option<String>>(1)?.unwrap_or_default(),
            ))
        })
        .expect("query messages")
        .map(|row| row.expect("message row"))
        .collect();

    // Non-null read first: a turn that journaled nothing would satisfy any
    // "no duplicates" assertion vacuously.
    assert!(
        messages.iter().any(|(actor, _)| actor == "user"),
        "Harn must journal the user message during the turn: {messages:?}",
    );
    assert!(
        messages.iter().any(|(actor, _)| actor == "assistant"),
        "Harn must journal the assistant reply during the turn: {messages:?}",
    );

    let headless_task = "Ask which output format to use, then continue best-effort.";
    let inspection_shape = inspection_reply_shape(&inspected);
    let assistant_reply = inspected["harn_view"]["visible_text"]
        .as_str()
        .unwrap_or_else(|| {
            panic!("canonical inspection carries the assistant reply: {inspection_shape}")
        });
    assert!(
        !assistant_reply.trim().is_empty(),
        "canonical inspection must retain a nonempty assistant reply: {inspection_shape}",
    );
    for (actor, text) in [("user", headless_task), ("assistant", assistant_reply)] {
        let occurrences = messages
            .iter()
            .filter(|(row_actor, row_text)| row_actor == actor && row_text == text)
            .count();
        assert_eq!(
            occurrences, 1,
            "the headless finalizer must not re-append the {actor} message Harn \
             already journaled; got {occurrences} copies in {messages:?}",
        );
    }
}

#[test]
fn agent_llm_mock_required_tool_events_accepts_native_tool_call() {
    let project = tempdir();
    let catalog = write_provider_catalog(&project);
    let mock_path = write_ask_user_mock(&project, "llm-mock-native-tool.jsonl");
    let flags = common::write_fixture_flags(&project, json!({}));

    let catalog = catalog.to_string_lossy().to_string();
    let mock_path = mock_path.to_string_lossy().to_string();
    let (stdout, code) = run_headless_with_env(
        &project,
        &[
            "--print-json",
            "agent",
            "--model",
            "fixture-fast",
            "--approve",
            "auto",
            "--no-web",
            "--timeout",
            AGENT_TEST_TIMEOUT_SECONDS,
            "--inactivity-timeout",
            AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
            "--llm-mock",
            &mock_path,
            "--require-tool-call-events",
            "--task",
            "Ask which output format to use, then continue best-effort.",
        ],
        None,
        &[
            ("BURIN_PROVIDER_CATALOG", catalog),
            (
                "BURIN_FLAGS_LOCAL_FILE",
                flags.to_string_lossy().into_owned(),
            ),
        ],
    );

    assert_eq!(code, 0, "{stdout}");
    let value = parse_stdout(&stdout);
    assert_plain_result_object(&value);
    assert_eq!(value["completed"], json!(true), "{value}");
    assert_eq!(value["outcome_kind"], Value::Null, "{value}");
    let tool_events = value["tool_call_events"]
        .as_array()
        .expect("tool_call_events array");
    assert!(
        tool_events
            .iter()
            .any(|event| event.get("tool_name").and_then(Value::as_str) == Some("ask_user")),
        "native tool_call mock must exercise the canonical tool path: {tool_events:?}",
    );
    let transcript_tools = value["transcript"]["tool_calls"]
        .as_array()
        .expect("readable transcript tool_calls array");
    assert_eq!(
        transcript_tools.len(),
        1,
        "the process-level envelope must coalesce lifecycle frames: {value}"
    );
    assert_eq!(transcript_tools[0]["name"], json!("ask_user"), "{value}");
    assert!(
        transcript_tools[0].get("input").is_some(),
        "the readable call must carry its input on the same row: {value}"
    );
    assert!(
        project.join(".harn/.gitignore").is_file(),
        "the canonical headless launch must self-ignore default Harn state"
    );
    assert!(
        value["usage"]["llm_call_attempts"]
            .as_u64()
            .unwrap_or_default()
            > 0,
        "the probe should report an LLM/mock attempt: {value}",
    );
}

#[test]
fn agent_llm_mock_required_tool_events_fails_closed_without_tool_events() {
    let project = tempdir();
    let catalog = write_text_provider_catalog(&project);
    let mock_path = write_done_mock(&project);

    let catalog = catalog.to_string_lossy().to_string();
    let mock_path = mock_path.to_string_lossy().to_string();
    let (stdout, code) = run_headless_with_env(
        &project,
        &[
            "--print-json",
            "agent",
            "--model",
            "fixture-fast",
            "--approve",
            "auto",
            "--no-web",
            "--timeout",
            AGENT_TEST_TIMEOUT_SECONDS,
            "--inactivity-timeout",
            AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
            "--llm-mock",
            &mock_path,
            "--require-tool-call-events",
            "--task",
            "Finish without using a tool.",
        ],
        None,
        &[("BURIN_PROVIDER_CATALOG", catalog)],
    );

    assert_ne!(
        code, 0,
        "a required-tool-events probe must fail closed on a text-only mock: {stdout}"
    );
    let value = parse_stdout(&stdout);
    assert_plain_result_object(&value);
    // `completed` and the exit code are one verdict (#9469): a probe that
    // fails closed exits nonzero, so it is not completed.
    assert_eq!(value["completed"], json!(false), "{value}");
    assert_eq!(value["outcome_kind"], json!("tool_path_not_exercised"));
    assert_eq!(value["tool_call_events"], json!([]));
    assert!(value["error"]
        .as_str()
        .is_some_and(|error| error.contains("zero tool_call_events")));
    let usage = &value["usage"];
    let attempts = usage["llm_calls"].as_u64().unwrap_or_default()
        + usage["llm_call_attempts"].as_u64().unwrap_or_default()
        + usage["iteration_attempts"].as_u64().unwrap_or_default();
    assert!(
        attempts > 0,
        "failure must prove the LLM/mock layer was reached: {value}",
    );
}

#[cfg(unix)]
#[test]
fn agent_from_pr_materializes_github_trigger_context() {
    let project = tempdir();
    let catalog = write_provider_catalog(&project);
    let fake_gh = project.join("gh");
    let gh_log = project.join("gh.log");
    burin_tui_util::test_exec::publish_shell_stub(
        &fake_gh,
        r#"set -eu
printf '%s\n' "$*" >> "$BURIN_FAKE_GH_LOG"
if [ "$1" = "pr" ] && [ "$2" = "view" ]; then
  cat <<'JSON'
{"number":3217,"title":"Add PR trigger","url":"https://github.com/example-org/example-repo/pull/3217","headRefName":"codex/pr-trigger-agent","baseRefName":"main","headRefOid":"abc123","body":"Please add a PR-trigger agent entrypoint.","author":{"login":"octo"},"reviewDecision":"REVIEW_REQUIRED","mergeable":"MERGEABLE","statusCheckRollup":[{"name":"unit","workflowName":"CI","status":"COMPLETED","conclusion":"SUCCESS"}]}
JSON
  exit 0
fi
if [ "$1" = "api" ] && [ "$2" = "repos/example-org/example-repo/pulls/3217" ]; then
  printf '%s\n' 'dddddddddddddddddddddddddddddddddddddddd'
  exit 0
fi
if [ "$1" = "pr" ] && [ "$2" = "diff" ]; then
  cat <<'DIFF'
diff --git a/src/lib.rs b/src/lib.rs
new file mode 100644
DIFF
  exit 0
fi
echo "unexpected gh args: $*" >&2
exit 42
"#,
    );

    let mock_path = write_pr_trigger_inspect_mock(&project);
    let flags = common::write_fixture_flags(&project, json!({}));

    let reference = "https://github.com/example-org/example-repo/pull/3217";
    let catalog = catalog.to_string_lossy().to_string();
    let mock_path = mock_path.to_string_lossy().to_string();
    let fake_gh = fake_gh.to_string_lossy().to_string();
    let gh_log_env = gh_log.to_string_lossy().to_string();
    let (stdout, code) = run_headless_with_env(
        &project,
        &[
            "--print-json",
            "agent",
            "--model",
            "fixture-fast",
            "--approve",
            "auto",
            "--no-web",
            "--timeout",
            AGENT_TEST_TIMEOUT_SECONDS,
            "--inactivity-timeout",
            AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
            "--llm-mock",
            &mock_path,
            "--from-pr",
            reference,
            "--trigger-comment",
            "@burin please inspect",
            "--task",
            "Please inspect this PR trigger.",
        ],
        None,
        &[
            ("BURIN_PROVIDER_CATALOG", catalog),
            ("BURIN_GH_BINARY", fake_gh),
            ("BURIN_FAKE_GH_LOG", gh_log_env),
            (
                "BURIN_FLAGS_LOCAL_FILE",
                flags.to_string_lossy().into_owned(),
            ),
        ],
    );

    assert_eq!(code, 0, "{stdout}");
    let value = parse_stdout(&stdout);
    assert_plain_result_object(&value);
    assert_eq!(value["completed"], json!(true), "{value}");
    assert_eq!(
        value["github_trigger"]["schema"],
        json!("burin.github_pr_trigger.v1")
    );
    assert_eq!(value["github_trigger"]["reference"], json!(reference));
    assert_eq!(
        value["github_trigger"]["repository"],
        json!("example-org/example-repo")
    );
    assert_eq!(value["github_trigger"]["number"], json!(3217));
    let gh_log = std::fs::read_to_string(gh_log).expect("read gh log");
    assert!(gh_log.contains("pr view 3217 --repo example-org/example-repo --json"));
    assert!(gh_log.contains("api repos/example-org/example-repo/pulls/3217 --jq .base.sha"));
    assert!(gh_log.contains("pr diff 3217 --repo example-org/example-repo --color never"));
}

/// A prompt error before the first model call must return an honest full result
/// object rather than either a four-key bare error or fabricated zero usage.
///
/// Driven through the production path: the real binary, a real engine whose
/// `session/prompt` returns a JSON-RPC error (a mode pipeline that fails to
/// compile: the setup class the ACP adapter reports as `generic_throw`). A
/// unit test that hand-builds a partial turn cannot prove production
/// reachability. Verified against a pre-fix binary, this identical input
/// produced exactly
/// `["completed", "error", "outcome_kind", "terminal_class"]`.
#[test]
fn pre_call_prompt_error_returns_full_result_with_null_usage() {
    let project = tempdir();
    let catalog = write_provider_catalog(&project);

    // A pipeline dir whose mode pipeline cannot compile makes the engine fail
    // the prompt itself instead of ending the turn in-band: the class that
    // used to collapse to the bare error.
    //
    // The tree is laid out the way a pinned pipelines directory must be
    // (bc#8954): a `harn.toml` project root, an installed package generation
    // beside it, and the pipelines at the canonical project-relative path.
    // Otherwise the pin is refused at startup and the binary never reaches the
    // engine, so this test would prove nothing about a prompt error. Only the
    // mode pipeline is broken, which is the one thing under test.
    let broken_root = project.join("broken-root");
    let pipelines = broken_root.join("Sources/BurinCore/Resources/pipelines");
    std::fs::create_dir_all(pipelines.join("mode")).expect("create broken pipeline dir");
    // A complete installed generation, not just a directory: the pin contract
    // reads `package-current.toml` and requires that generation's
    // `generation.toml`, `harn.lock`, `lease.lock` and `packages`, because a
    // bare directory is exactly the incomplete state whose first import fails
    // inside the run (bc#8965 review).
    let generation = broken_root.join(".harn/package-generations/generation-fixture");
    std::fs::create_dir_all(generation.join("packages")).expect("create fixture generation");
    for required in ["generation.toml", "harn.lock", "lease.lock"] {
        std::fs::write(generation.join(required), "# fixture\n")
            .expect("write generation artifact");
    }
    std::fs::write(
        broken_root.join(".harn/package-current.toml"),
        "schema_version = 1\ngeneration = \"generation-fixture\"\n",
    )
    .expect("write generation pointer");
    std::fs::write(broken_root.join("harn.toml"), "# fixture\n").expect("write fixture root");
    std::fs::write(
        pipelines.join("mode/auto.harn"),
        "fn main(harness: Harness) { this is not harn ",
    )
    .expect("write broken mode pipeline");

    // Never consumed (the prompt dies before a model call); present so the run
    // can never reach a live provider.
    let mock_path = project.join("llm-mock-prompt-error.jsonl");
    let header = common::mock_header();
    let aux = json!({
        "id": "auxiliary",
        "scope": "default",
        "consume": "sticky",
        "match": "*",
        "text": "generic"
    });
    // The judge entry is present for the same reason the absorber is: so this
    // fixture cannot reach a live provider by any route. This run dies on a
    // broken mode pipeline before the first model call, so nothing here is
    // consumed, but every fixture in this suite declares the judge the same
    // way and an unanswered judge must never be what a fixture relies on.
    let completion_judge =
        common::completion_judge_done_mock("The fixture reached its verified stop.");
    std::fs::write(&mock_path, format!("{header}\n{aux}\n{completion_judge}\n"))
        .expect("write llm mock");

    let env = [
        (
            "BURIN_PROVIDER_CATALOG",
            catalog.to_string_lossy().to_string(),
        ),
        (
            "BURIN_PIPELINE_DIR",
            pipelines.to_string_lossy().to_string(),
        ),
    ];
    let (stdout, code) = run_headless_with_env(
        &project,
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
            "--task",
            "Say hello.",
        ],
        None,
        &env,
    );

    assert_ne!(code, 0, "a prompt-error run must exit nonzero: {stdout}");
    let value = parse_stdout(&stdout);
    assert_plain_result_object(&value);
    assert_eq!(value["completed"], json!(false), "{value}");

    // The four-key bare error is the regression under test. The recovered
    // object carries the turn's evidence alongside the error fields.
    let keys: Vec<&String> = value.as_object().expect("object").keys().collect();
    assert!(
        keys.len() > 10,
        "expected the full result object, got the bare error shape: {keys:?}\n{value}"
    );
    assert_eq!(value["prompt_error"]["code"], json!(-32000), "{value}");
    assert_eq!(
        value["prompt_error"]["data"]["schema"],
        json!("harn.acp.prompt_error.v1"),
        "{value}"
    );
    assert!(
        value.get("tool_call_events").is_some_and(Value::is_array),
        "tool_call_events must survive the failure: {value}"
    );
    assert!(
        value.get("session_id").is_some_and(Value::is_string),
        "session identity must survive the failure: {value}"
    );
    // The authority receipt from the failed prepared run rides the recovered
    // partial turn instead of being flattened into an error string.
    assert!(
        value
            .get("authority_receipt")
            .is_some_and(|receipt| !receipt.is_null()),
        "authority receipt must survive the failure: {value}"
    );
    assert_eq!(value["authority_receipt"]["status"], "failed", "{value}");

    // This failure dies before any iteration opens, so the accumulator
    // measured nothing: usage must be null, never a fabricated all-zero
    // rollup (a failed run must not report zero usage it did not measure).
    assert!(
        value["usage"].is_null(),
        "unmeasured usage must be null, not zero: {value}"
    );

    // The typed terminal must classify instead of falling through to the
    // untagged bare shape with no evidence attached. These are the observed,
    // deterministic classes for a compile-failed mode pipeline.
    assert_eq!(value["terminal_class"], json!("generic_throw"), "{value}");
    assert_eq!(
        value["outcome_kind"],
        json!("loop_exit_untagged"),
        "{value}"
    );
}

/// bc#7150. A typed prompt error after a completed provider turn must preserve
/// the measured usage and full partial-turn evidence accumulated before the
/// failure. This is the acceptance path the pre-call regression cannot reach.
#[test]
fn mid_run_prompt_error_preserves_measured_usage_and_typed_terminal() {
    let project = tempdir();
    let catalog = write_provider_catalog(&project);
    let mock_path = write_measured_done_mock(&project);
    let pipeline = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/prompt_error_after_llm.harn")
        .to_string_lossy()
        .into_owned();

    let (stdout, code) = run_headless_with_env(
        &project,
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
            "--task",
            "Complete one deterministic provider turn.",
        ],
        None,
        &[
            (
                "BURIN_PROVIDER_CATALOG",
                catalog.to_string_lossy().into_owned(),
            ),
            ("BURIN_PIPELINE", pipeline),
        ],
    );

    assert_ne!(code, 0, "a prompt-error run must exit nonzero: {stdout}");
    let value = parse_stdout(&stdout);
    assert_plain_result_object(&value);
    assert_eq!(value["completed"], json!(false), "{value}");
    assert!(
        value.get("tool_call_events").is_some_and(Value::is_array),
        "full partial-turn evidence must survive: {value}"
    );
    assert!(
        value.get("authority_receipt").is_some_and(Value::is_object),
        "prepared-run authority evidence must survive: {value}"
    );
    assert_eq!(value["authority_receipt"]["status"], "failed", "{value}");

    let usage = value["usage"].as_object().expect("measured usage object");
    assert!(
        usage["input_tokens"]
            .as_u64()
            .is_some_and(|tokens| tokens >= 37),
        "measured input usage must survive: {value}"
    );
    assert!(
        usage["output_tokens"]
            .as_u64()
            .is_some_and(|tokens| tokens >= 5),
        "measured output usage must survive: {value}"
    );
    assert!(
        usage["llm_calls"].as_u64().is_some_and(|calls| calls >= 1),
        "the usage object must identify a completed provider call: {value}"
    );

    assert_eq!(value["prompt_error"]["code"], json!(-32000), "{value}");
    assert_eq!(
        value["prompt_error"]["data"],
        json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "resource_busy",
            "message": "fixture resource contention after one measured provider turn",
            "category": "resource_busy",
            "kind": "terminal",
            "reason": "resource_busy",
            "retryable": false
        }),
        "{value}"
    );
    assert_eq!(value["terminal_class"], json!("resource_busy"), "{value}");
    assert_eq!(
        value["outcome_kind"],
        json!("runtime_resource_busy"),
        "{value}"
    );
}
