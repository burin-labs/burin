//! End-to-end proof for the two mid-run control sources a headless run has:
//! the declared `--control-events` plan, and a control another process sends
//! over `--control-socket`.
//!
//! The driver suite
//! (`crates/burin-tui/headless/src/engine_driver_control_tests.rs`) proves the
//! half Burin owns: *when* a declared control fires and *which* ACP frame goes
//! out, over a synthetic frame stream. It deliberately cannot prove the half
//! Harn owns, because every frame there is pre-queued by the test author — a
//! fake engine that "stops" is only replaying the author's own choice.
//!
//! This suite runs the REAL `burin headless agent` binary against a
//! deterministic `--llm-mock` replay whose `agent.main` queue asks for three
//! sequential file creations. That makes the load-bearing assertion possible:
//! after an accepted stop, the THIRD file must not exist on disk. A file that
//! is absent because the agent loop halted is the only observable that
//! separates "the stop was honored" from "the receipt says a frame was sent".
//!
//! Test 3 is the negative control. The same fixture with no `--control-events`
//! must write all three files and report `control_events: null`, so a fixture
//! that could only ever write two files cannot make test 1 pass vacuously.
//!
//! # Where the cancel is observable
//!
//! `control_events.rs` documents Harn's typed terminal for a cancel
//! (`kind: "user_cancelled"`, `owner: "user"`). That is Harn's own record; it
//! reaches this envelope through the matched prompt response's
//! `_meta.harn.terminal`, even when cancellation preempts the loop's checkpoint.
//! The stop test requires that authority as well as actual stopped mutations.

use serde_json::{json, Value};
use sha2::{Digest, Sha256};

mod common;
#[path = "support/control_order.rs"]
mod control_order;
use common::{
    run_headless_with_env, write_provider_catalog_with_tool_support,
    AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS, AGENT_TEST_TIMEOUT_SECONDS,
};
use control_order::accepted_stop_order;

/// The three files the fixture's tool calls create, in order.
const FIRST_FILE: &str = "control_alpha.txt";
const SECOND_FILE: &str = "control_beta.txt";
const THIRD_FILE: &str = "control_gamma.txt";

/// The steered instruction, and the file the fixture writes ONLY when that text
/// is visible in the model prompt. See `write_steer_aware_mock`.
const STEER_TEXT: &str = "switch to auth_v2.go";
const STEER_ACK_FILE: &str = "control_steer_ack.txt";

const TASK: &str = "Create the three declared control fixture files in order.";
const GOAL_OBJECTIVE: &str = "Create the declared fixture files without changing the goal.";
const VERIFY_COMMAND: &str = "python3 -m unittest test_control_files.py";

/// Check complete output contents through a real project test runner.
fn write_control_verifier(dir: &std::path::Path, files: &[&str]) {
    let expected = serde_json::to_string(files).expect("serialize verifier file names");
    std::fs::write(
        dir.join("test_control_files.py"),
        format!(
            r#"from pathlib import Path
import unittest

class ControlFiles(unittest.TestCase):
    def test_declared_outputs(self):
        for name in {expected}:
            with self.subTest(path=name):
                self.assertEqual(Path(name).read_text(), f'{{name}} written by the control-events fixture\n')
"#
        ),
    )
    .expect("write real control fixture verifier");
}

fn verify_row() -> Value {
    json!({
        "id": "verify-outputs",
        "scope": "agent.main",
        "consume": "once",
        "match": "*",
        "tool_calls": [{"name": "verify", "arguments": {}}]
    })
}

fn assert_redirect_replaced_goal(value: &Value, stdout: &str) {
    assert_eq!(value["completed"], true, "{stdout}");
    assert_eq!(value["terminal"]["kind"], "natural", "{stdout}");
    let observations = value["session_goal_observations"]
        .as_array()
        .expect("goal observations");
    let after = observations
        .iter()
        .find(|entry| entry["phase"] == "after_loop")
        .expect("after-loop goal");
    assert_eq!(
        after["objective_digest"],
        objective_digest(STEER_TEXT),
        "{stdout}"
    );
    assert_eq!(
        value["completion_receipt"]["product_session"]["declared_verify_command"], "",
        "{stdout}"
    );
    assert!(
        !value["tool_call_events"]
            .as_array()
            .expect("tool calls")
            .iter()
            .any(|call| call["tool_name"] == "verify"),
        "the withdrawn verifier must not run: {stdout}"
    );
}

fn assert_verifier_passed(value: &Value, stdout: &str) {
    let calls = value["tool_call_events"]
        .as_array()
        .expect("tool call events");
    assert!(
        calls
            .iter()
            .any(|call| { call["tool_name"] == "verify" && call["status"] == "completed" }),
        "the fixture never invoked its real verifier: {stdout}"
    );
    // Dispatch may return a running handle; the completion owner joins it.
    let receipt = &value["completion_receipt"];
    let session = value["session_id"]
        .as_str()
        .filter(|session| !session.is_empty())
        .expect("the verifier proof names its product session");
    assert_eq!(receipt["schema"], "burin.completion_receipt.v1");
    assert_eq!(receipt["owner_session_id"], session);
    assert_eq!(receipt["session_id"], session);
    assert_eq!(receipt["gate_passed"], true, "{receipt}");
    let product = &receipt["product_session"];
    assert_eq!(
        product["declared_verify_command"],
        "python3 -m unittest test_control_files.py"
    );
    for field in [
        "any_verification_ran",
        "declared_verifier_passed",
        "passed",
        "saw_write",
    ] {
        assert_eq!(
            product[field], true,
            "terminal verification field {field}: {receipt}"
        );
    }
}

fn completed_verifier_fixture(command_status: &str) -> Value {
    json!({
        "session_id": "fixture-session",
        "tool_call_events": [{
            "tool_name": "verify", "status": "completed",
            "raw_output": {"data": {"command_status": command_status}}
        }],
        "completion_receipt": {
            "schema": "burin.completion_receipt.v1",
            "owner_session_id": "fixture-session",
            "session_id": "fixture-session",
            "gate_passed": true,
            "product_session": {
                "any_verification_ran": true,
                "declared_verifier_passed": true,
                "declared_verify_command": "python3 -m unittest test_control_files.py",
                "passed": true,
                "saw_write": true
            }
        }
    })
}

#[test]
fn a_verifier_that_finishes_after_its_dispatch_receipt_is_accepted() {
    assert_verifier_passed(
        &completed_verifier_fixture("running"),
        "terminal receipt control",
    );
}

#[test]
fn a_verifier_without_matching_terminal_success_is_rejected() {
    for (pointer, replacement) in [
        ("/completion_receipt", Value::Null),
        ("/completion_receipt/schema", json!("unknown")),
        (
            "/completion_receipt/owner_session_id",
            json!("another-session"),
        ),
        ("/completion_receipt/session_id", json!("another-session")),
        ("/completion_receipt/gate_passed", json!(false)),
        (
            "/completion_receipt/product_session/declared_verifier_passed",
            json!(false),
        ),
        (
            "/completion_receipt/product_session/declared_verify_command",
            json!("true"),
        ),
        (
            "/completion_receipt/product_session/any_verification_ran",
            json!(false),
        ),
        ("/completion_receipt/product_session/passed", json!(false)),
        (
            "/completion_receipt/product_session/saw_write",
            json!(false),
        ),
        ("/tool_call_events", json!([])),
        ("/session_id", json!("")),
    ] {
        let mut value = completed_verifier_fixture("succeeded");
        *value.pointer_mut(pointer).expect("control field exists") = replacement;
        assert!(
            std::panic::catch_unwind(|| assert_verifier_passed(&value, "negative control"))
                .is_err(),
            "terminal verification accepted corrupt evidence at {pointer}"
        );
    }
    assert_verifier_passed(&completed_verifier_fixture("succeeded"), "positive control");
}

/// Absorbs every non-`agent.main` call (planner, summarizer, ...) so an
/// auxiliary pipeline call cannot consume a row written for the agent turn.
fn llm_mock_auxiliary_absorber() -> Value {
    json!({
        "id": "auxiliary",
        "scope": "default",
        "consume": "sticky",
        "match": "*",
        "text": "generic"
    })
}

/// One `agent.main` row that creates `path` through the canonical workspace
/// mutation tool. `edit` with `action: "create"` is the real write surface (see
/// `pipelines/lib/tools/annotations.harn` and `edit-dispatch.harn`); there is no
/// separate `write_file` tool in this product.
fn create_file_row(id: &str, path: &str) -> Value {
    json!({
        "id": id,
        "scope": "agent.main",
        "consume": "once",
        "match": "*",
        "tool_calls": [{
            "name": "edit",
            "arguments": {
                "action": "create",
                "path": path,
                "content": format!("{path} written by the control-events fixture\n"),
                "overwrite": true
            }
        }]
    })
}

fn done_row(id: &str) -> Value {
    json!({
        "id": id,
        "scope": "agent.main",
        "consume": "sticky",
        "match": "*",
        "text": "All fixture files are written.\n\n<done>##DONE##</done>"
    })
}

fn write_mock(dir: &std::path::Path, file_name: &str, rows: &[Value]) -> std::path::PathBuf {
    let path = dir.join(file_name);
    let mut body = common::mock_header().to_string();
    for row in rows {
        body.push('\n');
        body.push_str(&row.to_string());
    }
    body.push('\n');
    std::fs::write(&path, body).expect("write llm mock");
    path
}

/// Three sequential file-creating tool calls, then the done sentinel.
///
/// Rows are `consume: "once"` with a `*` match, so scoped replay hands them out
/// FIFO: one tool call per model iteration, in file order.
fn write_three_write_mock(dir: &std::path::Path) -> std::path::PathBuf {
    write_control_verifier(dir, &[FIRST_FILE, SECOND_FILE, THIRD_FILE]);
    std::fs::write(dir.join("control_barrier.py"), "from pathlib import Path\nimport time\nPath('control_barrier_ready').write_text('ready')\nwhile not Path('control_barrier_release').exists():\n    time.sleep(0.01)\n").expect("write deterministic control barrier");
    write_mock(
        dir,
        "llm-mock-control-three-writes.jsonl",
        &common::with_completion_judge(
            [
                llm_mock_auxiliary_absorber(),
                create_file_row("write-1", FIRST_FILE),
                create_file_row("write-2", SECOND_FILE),
                json!({"id": "barrier", "scope": "agent.main", "consume": "once", "match": "*",
                       "tool_calls": [{"name": "run", "arguments": {"command": "python3 control_barrier.py"}}]}),
                create_file_row("write-3", THIRD_FILE),
                verify_row(),
                done_row("done"),
            ],
            "The declared fixture files were written.",
        ),
    )
}

/// The same three writes, plus one row gated on the steered text.
///
/// `steer-ack` sits between the first and second write and matches ONLY a
/// prompt containing `STEER_TEXT`. Scoped replay is first-match-wins over the
/// unconsumed rows in file order, so:
///
/// - if the injected user message reached the model, `steer-ack` is the first
///   matching row and `STEER_ACK_FILE` appears on disk;
/// - if the steer was dropped, `steer-ack` never matches, `write-2` is taken
///   instead, and that file never appears.
///
/// That makes the steered text an observable on the real path rather than a
/// re-read of our own receipt.
fn write_steer_aware_mock(dir: &std::path::Path) -> std::path::PathBuf {
    write_control_verifier(dir, &[FIRST_FILE, SECOND_FILE, THIRD_FILE]);
    write_mock(
        dir,
        "llm-mock-control-steer.jsonl",
        &common::with_completion_judge(
            [
                llm_mock_auxiliary_absorber(),
                create_file_row("write-1", FIRST_FILE),
                json!({
                    "id": "steer-ack",
                    "scope": "agent.main",
                    "consume": "once",
                    "match": format!("*{STEER_TEXT}*"),
                    "tool_calls": [{
                        "name": "edit",
                        "arguments": {
                            "action": "create",
                            "path": STEER_ACK_FILE,
                            "content": format!("acknowledged steer: {STEER_TEXT}\n"),
                            "overwrite": true
                        }
                    }]
                }),
                create_file_row("write-2", SECOND_FILE),
                create_file_row("write-3", THIRD_FILE),
                done_row("done"),
            ],
            "The declared fixture files were written.",
        ),
    )
}

struct Run {
    value: Value,
    stdout: String,
    code: i32,
}

fn assert_authority_terminal(project: &std::path::Path, run: &Run, status: &str) {
    let receipt = &run.value["authority_receipt"];
    assert_eq!(receipt["status"], status, "{}", run.stdout);
    assert_eq!(receipt["executor_invoked"], true, "{}", run.stdout);
    let _: burin_tui_engine::AgentTerminalOutcome =
        serde_json::from_value(run.value["terminal"].clone()).expect("typed producer terminal");
    for field in ["kind", "reason", "owner"] {
        assert_eq!(
            receipt["agent_terminal"][field],
            run.value["terminal"][field]
        );
        assert!(receipt["agent_terminal"][field].is_string());
    }
    let path = std::path::Path::new(
        run.value["authority_receipt_path"]
            .as_str()
            .expect("authority receipt path"),
    )
    .canonicalize()
    .expect("persisted authority receipt");
    assert!(path.starts_with(project.canonicalize().unwrap()));
    let persisted: Vec<Value> = std::fs::read_to_string(path)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).expect("authority NDJSON"))
        .filter(|row: &Value| matches!(row["stage"].as_str(), Some("terminal" | "stopped")))
        .collect();
    assert_eq!(persisted.len(), 1, "exactly one terminal authority receipt");
    assert_eq!(&persisted[0], receipt);
    assert_eq!(
        receipt["stage"],
        if status == "stopped" {
            "stopped"
        } else {
            "terminal"
        }
    );
}

/// Run the real headless binary in `project` with the fixture at `mock_path`
/// and an optional `--control-events` plan.
fn run_control_fixture(
    project: &std::path::Path,
    mock_path: &std::path::Path,
    control_events: Option<&str>,
) -> Run {
    let catalog = write_provider_catalog_with_tool_support(
        project,
        "provider-catalog.json",
        true,
        false,
        "native",
    );
    let mock_arg = mock_path.to_str().expect("mock path").to_string();
    let mut args: Vec<String> = vec![
        "--print-json".into(),
        "agent".into(),
        "--model".into(),
        "fixture-fast".into(),
        "--approve".into(),
        "auto".into(),
        "--trust-workspace".into(),
        "--no-web".into(),
        "--timeout".into(),
        AGENT_TEST_TIMEOUT_SECONDS.into(),
        "--inactivity-timeout".into(),
        AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS.into(),
        "--llm-mock".into(),
        mock_arg,
        "--goal".into(),
        GOAL_OBJECTIVE.into(),
        "--verify-command".into(),
        VERIFY_COMMAND.into(),
        "--require-tool-call-events".into(),
    ];
    if let Some(plan) = control_events {
        args.push("--control-events".into());
        args.push(plan.to_string());
    }
    args.push("--task".into());
    args.push(TASK.into());
    let borrowed: Vec<&str> = args.iter().map(String::as_str).collect();
    let execute = || {
        run_headless_with_env(
            project,
            &borrowed,
            None,
            &[(
                "BURIN_PROVIDER_CATALOG",
                catalog.to_string_lossy().into_owned(),
            )],
        )
    };
    let (stdout, code) = if project.join("control_barrier.py").exists() {
        let replacement_goal = control_events.and_then(|raw| {
            let plan: Value = serde_json::from_str(raw).expect("declared control fixture");
            plan[0]["goal"]["objective"].as_str().map(str::to_owned)
        });
        std::thread::scope(|scope| {
            let run = scope.spawn(execute);
            while !run.is_finished() {
                if project.join("control_barrier_ready").exists()
                    && (control_events.is_none()
                        || replacement_goal
                            .as_deref()
                            .is_some_and(|goal| control_order::has_accepted_goal(project, goal)))
                {
                    std::fs::write(project.join("control_barrier_release"), "release")
                        .expect("release uncontrolled fixture");
                }
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
            run.join().expect("control fixture worker")
        })
    } else {
        execute()
    };
    let value = serde_json::from_str(stdout.trim()).unwrap_or_else(|error| {
        panic!("headless stdout was not one JSON value: {error}\n--- stdout ---\n{stdout}")
    });
    Run {
        value,
        stdout,
        code,
    }
}

fn objective_digest(value: &str) -> String {
    hex::encode(Sha256::digest(value.as_bytes()))
}

#[path = "support/explicit_retarget.rs"]
mod explicit_retarget;

fn assert_fixture_write(project: &std::path::Path, name: &str, stdout: &str) {
    let actual = std::fs::read_to_string(project.join(name))
        .unwrap_or_else(|error| panic!("fixture write {name} is unreadable: {error}\n{stdout}"));
    assert_eq!(
        actual,
        format!("{name} written by the control-events fixture\n"),
        "{stdout}"
    );
}

fn project_dir() -> tempfile::TempDir {
    tempfile::Builder::new()
        .prefix("burin-control-events-")
        .tempdir()
        .expect("create control-events fixture project")
}

#[test]
fn a_midflight_stop_ends_the_turn_and_no_later_tool_runs() {
    let project = project_dir();
    let project = project.path();
    let mock_path = write_three_write_mock(project);
    let run = run_control_fixture(
        project,
        &mock_path,
        Some(r#"[{"afterToolCalls":2,"kind":"stop"}]"#),
    );
    let value = &run.value;
    assert_authority_terminal(project, &run, "stopped");
    let order = accepted_stop_order(project, &run.value);

    let fired = value["control_events"]["fired"]
        .as_array()
        .unwrap_or_else(|| panic!("control_events.fired array: {}", run.stdout));
    assert_eq!(fired.len(), 1, "exactly one control fired: {}", run.stdout);
    assert_eq!(
        fired[0]["method"],
        json!("session/cancel"),
        "{}",
        run.stdout
    );
    assert_eq!(
        fired[0]["fired_at_tool_calls"],
        json!(2),
        "the stop fired on the second settled tool call: {}",
        run.stdout
    );
    assert_eq!(
        value["control_events"]["unfired"],
        json!([]),
        "no declared control was left armed and undelivered: {}",
        run.stdout
    );

    // `stopReason` is discriminating rather than vacuous: an uncontrolled run
    // of this same fixture reports `end_turn` (asserted in the negative-control
    // test below), so this value appears only when a cancel was accepted.
    assert_eq!(
        value["prompt_result"]["stopReason"],
        json!("cancelled"),
        "an accepted stop must end the turn as a cancellation, not a normal \
         end_turn: {}",
        run.stdout
    );
    assert_eq!(
        value["control_events"]["stop_accepted"],
        json!(true),
        "the named receipt requires both the fired stop and cancelled prompt result: {}",
        run.stdout
    );
    assert_eq!(
        value["terminal"]["kind"],
        json!("user_cancelled"),
        "{}",
        run.stdout
    );
    assert_eq!(value["terminal"]["owner"], json!("user"), "{}", run.stdout);
    assert_eq!(
        value["terminal"]["reason"],
        json!("session/cancel"),
        "{}",
        run.stdout
    );
    assert_eq!(value["completed"], json!(false), "{}", run.stdout);
    assert!(
        run.code > 0,
        "a stopped run must exit ordinarily with a nonzero status, not signal death: {}",
        run.stdout
    );
    assert_eq!(
        value["terminal"], value["prompt_result"]["_meta"]["harn"]["terminal"],
        "the producer's complete typed terminal must survive projection: {}",
        run.stdout
    );

    // The load-bearing assertion. The receipt only proves a frame went out; the
    // absent third file proves no stale tool work continued past the stop.
    assert_fixture_write(project, FIRST_FILE, &run.stdout);
    assert_fixture_write(project, SECOND_FILE, &run.stdout);
    assert!(
        !project.join(THIRD_FILE).exists(),
        "a tool beyond the deterministic stop barrier reached the workspace; order={order}: {}",
        run.stdout
    );
    let calls = value["transcript"]["tool_calls"]
        .as_array()
        .expect("measured tool calls");
    assert_eq!(
        calls.iter().filter(|call| call["name"] == "edit").count(),
        2,
        "exactly the two pre-stop edits must be recorded: {}",
        run.stdout
    );
    assert!(
        calls.len() <= 3
            && calls
                .iter()
                .all(|call| call["name"] == "edit" || call["name"] == "run"),
        "only the two edits and the optional in-flight barrier may start: {}",
        run.stdout
    );
}

#[test]
fn a_midflight_steer_is_delivered_and_the_turn_continues() {
    let matrix: Value = serde_json::from_str(include_str!(
        "../../../../spec/cross-surface-acceptance.json"
    ))
    .expect("cross-surface acceptance matrix");
    let scenario = matrix["scenarios"]
        .as_array()
        .expect("acceptance scenarios")
        .iter()
        .find(|scenario| scenario["id"] == "mid_turn_steering")
        .expect("mid-turn steering scenario");
    assert_eq!(
        scenario["surface_support"]["tui-headless"],
        json!({
            "status": "supported",
            "assertions": [
                "session_inject_steer_request",
                "headless_delivery_receipt",
                "goal_objective_follows_steer"
            ]
        }),
        "the acceptance contract must name the headless behavior this CLI test exercises"
    );
    let project = project_dir();
    let project = project.path();
    let mock_path = write_steer_aware_mock(project);
    let plan = format!(r#"[{{"afterToolCalls":1,"kind":"steer","text":"{STEER_TEXT}"}}]"#);
    let run = run_control_fixture(project, &mock_path, Some(&plan));
    let value = &run.value;
    assert_redirect_replaced_goal(value, &run.stdout);

    let fired = value["control_events"]["fired"]
        .as_array()
        .unwrap_or_else(|| panic!("control_events.fired array: {}", run.stdout));
    assert_eq!(fired.len(), 1, "exactly one control fired: {}", run.stdout);
    assert_eq!(
        fired[0]["method"],
        json!("session/prompt"),
        "{}",
        run.stdout
    );
    assert_eq!(fired[0]["text"], json!(STEER_TEXT), "{}", run.stdout);
    assert_eq!(
        fired[0]["delivery"],
        json!("inserted"),
        "Harn answered the steer with its insertion receipt: {}",
        run.stdout
    );
    assert_eq!(
        fired[0]["fired_at_tool_calls"],
        json!(1),
        "the steer fired on the first settled tool call: {}",
        run.stdout
    );
    assert_eq!(
        value["control_events"]["unfired"],
        json!([]),
        "no declared control was left armed and undelivered: {}",
        run.stdout
    );

    // A steer is a redirect, not a termination. Checked on both surfaces that
    // can carry a cancellation: Harn's typed terminal (when the run reached its
    // wrap-up at all) and the ACP prompt result.
    assert_ne!(
        value["terminal"]["kind"],
        json!("user_cancelled"),
        "a steer must not end the turn the way a stop does: {}",
        run.stdout
    );
    assert_ne!(
        value["prompt_result"]["stopReason"],
        json!("cancelled"),
        "a steer must not cancel the turn: {}",
        run.stdout
    );

    // The real observable for delivery: the fixture row that writes this file
    // matches ONLY a prompt containing the steered text, so the file exists if
    // and only if the injected user message reached the model.
    assert!(
        project.join(STEER_ACK_FILE).exists(),
        "the steered text never reached the model prompt: {}",
        run.stdout
    );
    assert!(
        project.join(FIRST_FILE).exists(),
        "the pre-steer write must have landed: {}",
        run.stdout
    );

    // Second, independent observable: the steered text is in the run's own
    // transcript projection, not only in our receipt.
    assert!(
        value["transcript"].to_string().contains(STEER_TEXT)
            || value["tool_call_events"].to_string().contains(STEER_TEXT),
        "the steered text is absent from the run transcript: {}",
        run.stdout
    );

    // Confirm the launch goal existed before the delivered direction replaced it.
    let observations = value["session_goal_observations"]
        .as_array()
        .unwrap_or_else(|| panic!("goal observations missing: {}", run.stdout));
    let before = observations
        .iter()
        .find(|entry| entry["phase"] == "before_loop")
        .unwrap_or_else(|| panic!("before-loop goal observation missing: {}", run.stdout));
    let after = observations
        .iter()
        .find(|entry| entry["phase"] == "after_loop")
        .unwrap_or_else(|| panic!("after-loop goal observation missing: {}", run.stdout));
    assert_eq!(
        before["objective_digest"],
        objective_digest(GOAL_OBJECTIVE),
        "the declared launch goal was not reached: {}",
        run.stdout
    );
    assert_eq!(
        after["objective_digest"],
        objective_digest(STEER_TEXT),
        "the delivered words did not replace the saved objective: {}",
        run.stdout
    );
}

#[test]
fn a_run_with_no_control_events_reports_null() {
    // Negative control. Without this, a fixture that could only ever produce
    // two writes would make the stop test pass for the wrong reason.
    let project = project_dir();
    let project = project.path();
    let mock_path = write_three_write_mock(project);
    let run = run_control_fixture(project, &mock_path, None);

    assert_authority_terminal(project, &run, "completed");
    assert_eq!(run.code, 0, "{}", run.stdout);
    assert_eq!(
        run.value["control_events"],
        Value::Null,
        "an undeclared plan must report null, not an empty receipt: {}",
        run.stdout
    );
    // Pins the discriminating half of the stop test's `stopReason` assertion:
    // this fixture's uncontrolled run ends `end_turn`, so `cancelled` there can
    // only come from the accepted cancel.
    assert_eq!(
        run.value["prompt_result"]["stopReason"],
        json!("end_turn"),
        "the uncontrolled run must end normally: {}",
        run.stdout
    );
    assert_eq!(run.value["completed"], json!(true), "{}", run.stdout);
    assert_verifier_passed(&run.value, &run.stdout);
    assert_ne!(
        run.value["terminal"]["kind"],
        json!("user_cancelled"),
        "{}",
        run.stdout
    );
    assert_eq!(
        run.value["transcript"]["tool_calls"]
            .as_array()
            .expect("tool calls")
            .len(),
        5 // Three writes, the released barrier and the real verifier.
    );
    for name in [FIRST_FILE, SECOND_FILE, THIRD_FILE] {
        assert_fixture_write(project, name, &run.stdout);
    }
}

// ---------------------------------------------------------------------------
// Source 2: a control another process sends over the run's control socket.
//
// Everything above is the run obeying its OWN argv: `--control-events` is a
// plan the run was launched with, and a controller that never existed produces
// an identical envelope. These three prove the fleet claim instead — the
// control is sent by a DIFFERENT process, after the run is already going, over
// a socket it found by path.
//
// They live in this file rather than their own because every integration test
// target in this crate links all of Harn into its own binary, and the topic is
// the same one: when a mid-run control fires and which ACP frame goes out.
//
// The fixture runs `sleep` as its middle tool call, so there is a real window
// in which the turn is in flight and the controller is deciding. The
// load-bearing assertion is the same one the declared-control tests use: after
// an accepted stop, the file the NEXT tool call would have written must not
// exist. `a_socket_run_nobody_stops_writes_every_file` is the negative control.
// ---------------------------------------------------------------------------

#[cfg(unix)]
mod control_socket {
    use super::common::{
        acquire_headless_process_lane, bundled_pipelines_dir, with_completion_judge,
        with_hermetic_burin_home, with_hermetic_harn_roots,
        write_provider_catalog_with_tool_support, HeadlessProcessLane,
    };
    use super::{
        assert_fixture_write, assert_redirect_replaced_goal, assert_verifier_passed,
        create_file_row, done_row, llm_mock_auxiliary_absorber, verify_row, write_control_verifier,
        write_mock, AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS, AGENT_TEST_TIMEOUT_SECONDS, STEER_TEXT,
        VERIFY_COMMAND,
    };
    use burin_tui_headless::control_socket::MAX_SOCKET_PATH_BYTES;
    use serde_json::{json, Value};
    use std::io::{BufRead, BufReader, Read, Write};
    use std::os::unix::net::UnixStream;
    use std::path::{Path, PathBuf};
    use std::process::{Child, Command, Stdio};
    use std::time::{Duration, Instant};

    const SOCKET_FIRST_FILE: &str = "socket_alpha.txt";
    const SOCKET_AFTER_SLEEP_FILE: &str = "socket_beta.txt";
    const SOCKET_STEER_ACK_FILE: &str = "socket_steer_ack.txt";
    const SOCKET_HELD_FILE: &str = "socket_held.txt";
    const SOCKET_INFLIGHT_FILE: &str = "socket_inflight_effect.txt";
    const SOCKET_TASK: &str = "Create the socket fixture files in order.";

    /// How long the fixture's middle tool call runs. Wide enough that a
    /// controller which has already seen `state: "running"` cannot lose the
    /// race, short enough that the negative control finishes quickly.
    const SLEEP_SECONDS: u32 = 8;

    /// Ceiling on waiting for the run to become addressable. A failure here is
    /// a real defect (the run never published its session), not a slow machine.
    const READY_TIMEOUT: Duration = Duration::from_secs(120);

    fn socket_project_dir() -> tempfile::TempDir {
        tempfile::Builder::new()
            .prefix("burin-control-socket-")
            .tempdir()
            .expect("create control-socket fixture project")
    }

    /// A home for the run's control socket that is short enough to bind.
    ///
    /// A Unix socket address is a fixed-size struct, so the path has a hard
    /// byte ceiling ([`MAX_SOCKET_PATH_BYTES`]). The fixture project cannot
    /// host the socket: it lives under `$TMPDIR`, which is five bytes on Linux
    /// and about forty-nine on macOS, and nested inside this suite's own
    /// scrubbed root a macOS path reached 124 bytes. The run then refused to
    /// start and all three socket tests failed before anything bound, on a Mac
    /// only — which is why CI, where these tests run on Linux, never saw it.
    ///
    /// `/tmp` is an OS temporary directory on every platform this module
    /// compiles for, and only the socket lives here; the fixture project,
    /// mocks, and written files all stay in the suite's own root.
    fn socket_home() -> tempfile::TempDir {
        tempfile::Builder::new()
            .prefix("bcs-")
            .tempdir_in("/tmp")
            .expect("create control-socket directory")
    }

    /// The socket path inside [`socket_home`], proven bindable before use.
    ///
    /// The assertion is the falsifier for the defect above: a future change
    /// that lengthens the prefix, the file name, or the base directory fails
    /// here naming the measured length, instead of as a run that exited 1
    /// before it became controllable.
    fn socket_path(home: &tempfile::TempDir) -> PathBuf {
        let path = home.path().join("run-control.sock");
        let length = path.as_os_str().as_encoded_bytes().len();
        assert!(
            length <= MAX_SOCKET_PATH_BYTES,
            "the fixture's own control-socket path is {length} bytes, over the \
             {MAX_SOCKET_PATH_BYTES}-byte ceiling: {}",
            path.display()
        );
        path
    }

    /// The window the controller acts in. A shell sleep is a real in-flight tool
    /// call, so a stop that lands here also exercises cancellation reaching a
    /// running child rather than only the model loop.
    fn sleep_row(id: &str, dir: &Path) -> Value {
        std::fs::write(dir.join("control_inflight.py"), format!("from pathlib import Path\nimport time\nPath('{SOCKET_INFLIGHT_FILE}').write_text('effect started')\ntime.sleep({SLEEP_SECONDS})\n")).expect("write in-flight effect fixture");
        json!({
            "id": id,
            "scope": "agent.main",
            "consume": "once",
            "match": "*",
            "tool_calls": [{
                "name": "run",
                "arguments": { "command": "python3 control_inflight.py" }
            }]
        })
    }

    /// write, sleep, write, verify, done.
    fn write_sleep_mock(dir: &Path) -> std::path::PathBuf {
        write_control_verifier(dir, &[SOCKET_FIRST_FILE, SOCKET_AFTER_SLEEP_FILE]);
        write_mock(
            dir,
            "llm-mock-socket-sleep.jsonl",
            &with_completion_judge(
                [
                    llm_mock_auxiliary_absorber(),
                    create_file_row("write-1", SOCKET_FIRST_FILE),
                    sleep_row("hold", dir),
                    create_file_row("write-2", SOCKET_AFTER_SLEEP_FILE),
                    verify_row(),
                    done_row("done"),
                ],
                "The socket fixture files were written.",
            ),
        )
    }

    /// Same shape, plus a row that matches ONLY a prompt carrying the steered text.
    ///
    /// The file it writes is the observable for delivery: it exists if and only if
    /// the injected user message reached the model prompt, which no receipt of ours
    /// can establish.
    fn write_steer_mock(dir: &Path) -> std::path::PathBuf {
        write_control_verifier(dir, &[SOCKET_FIRST_FILE, SOCKET_AFTER_SLEEP_FILE]);
        write_mock(
            dir,
            "llm-mock-socket-steer.jsonl",
            &with_completion_judge(
                [
                    llm_mock_auxiliary_absorber(),
                    create_file_row("write-1", SOCKET_FIRST_FILE),
                    sleep_row("hold", dir),
                    json!({
                        "id": "steer-ack",
                        "scope": "agent.main",
                        "consume": "once",
                        "match": format!("*{STEER_TEXT}*"),
                        "tool_calls": [{
                            "name": "edit",
                            "arguments": {
                                "action": "create",
                                "path": SOCKET_STEER_ACK_FILE,
                                "content": format!("acknowledged steer: {STEER_TEXT}\n"),
                                "overwrite": true
                            }
                        }]
                    }),
                    create_file_row("write-2", SOCKET_AFTER_SLEEP_FILE),
                    done_row("done"),
                ],
                "The socket fixture files were written.",
            ),
        )
    }

    /// A spawned run plus the process lane it holds. The lane must outlive the
    /// child: dropping it early would let another test start a second harn-linked
    /// run in the same lane and contend for the same state roots.
    struct Spawned {
        child: Child,
        _lane: HeadlessProcessLane,
    }

    /// Spawn the real headless binary with a control socket bound, stdout piped.
    fn spawn_run(project: &Path, mock_path: &Path, socket: &Path) -> Spawned {
        spawn_run_with_goal(project, mock_path, socket, false)
    }

    fn spawn_run_with_goal(
        project: &Path,
        mock_path: &Path,
        socket: &Path,
        declared_goal: bool,
    ) -> Spawned {
        let catalog = write_provider_catalog_with_tool_support(
            project,
            "provider-catalog.json",
            true,
            false,
            "native",
        );
        let lane = acquire_headless_process_lane();
        let mut command = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"));
        command
            .arg("headless")
            .arg("--project")
            .arg(project)
            .args([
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
            ])
            .arg("--llm-mock")
            .arg(mock_path)
            .arg("--verify-command")
            .arg(VERIFY_COMMAND)
            .arg("--require-tool-call-events")
            .arg("--control-socket")
            .arg(socket)
            .arg("--task")
            .arg(SOCKET_TASK)
            .env("BURIN_PIPELINE_DIR", bundled_pipelines_dir())
            .env("BURIN_SKIP_KEYCHAIN", "1")
            .env("BURIN_PROVIDER_CATALOG", &catalog)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        with_hermetic_burin_home(&mut command, project);
        if declared_goal {
            command.args(["--goal", SOCKET_TASK]);
        }
        with_hermetic_harn_roots(&mut command, project);
        lane.apply_isolation(&mut command);
        Spawned {
            child: command.spawn().expect("spawn burin headless agent"),
            _lane: lane,
        }
    }

    /// One request, one response, on a fresh connection. Mirrors what the
    /// `burin headless session --control-socket` client does.
    fn call(socket: &Path, method: &str, params: Value) -> Value {
        let mut stream = UnixStream::connect(socket)
            .unwrap_or_else(|error| panic!("connect {}: {error}", socket.display()));
        stream
            .set_read_timeout(Some(Duration::from_secs(30)))
            .expect("read timeout");
        let request = json!({"jsonrpc": "2.0", "id": 1, "method": method, "params": params});
        stream
            .write_all(format!("{request}\n").as_bytes())
            .expect("write request");
        stream.flush().ok();
        let mut line = String::new();
        BufReader::new(&stream)
            .read_line(&mut line)
            .expect("read response");
        serde_json::from_str(line.trim())
            .unwrap_or_else(|error| panic!("decode {method} response {line:?}: {error}"))
    }

    /// Read a dead child's pipe to the end, for a failure message.
    ///
    /// Only ever called after `try_wait` reported the child gone, so the write
    /// end is closed and the read terminates. An unreadable or empty pipe says
    /// so rather than vanishing, because "the child said nothing" and "nobody
    /// looked" are different facts and must not print the same way.
    fn drain<R: std::io::Read>(pipe: Option<R>) -> String {
        let Some(mut pipe) = pipe else {
            return "<already consumed>".to_string();
        };
        let mut text = String::new();
        match pipe.read_to_string(&mut text) {
            Ok(_) if text.trim().is_empty() => "<empty>".to_string(),
            Ok(_) => text.trim().to_string(),
            Err(error) => format!("<unreadable: {error}>"),
        }
    }

    /// Block until the run is addressable, then answer its live status.
    ///
    /// Requires BOTH `state: "running"` and a settled tool call, so the control
    /// below is sent while the fixture is inside its sleep rather than during
    /// bring-up. A run that never gets there fails the test rather than letting the
    /// control quietly arrive too late.
    fn wait_until_running(socket: &Path, child: &mut Child, project: &Path) -> Value {
        let deadline = Instant::now() + READY_TIMEOUT;
        let mut last = Value::Null;
        while Instant::now() < deadline {
            if let Ok(Some(status)) = child.try_wait() {
                // Drain what the child said before blaming the child. Its
                // stderr is already piped, so a bare exit status here is a
                // receipt with the cause cut off: every environment fault —
                // an unresolvable pipelines root, a missing catalog, a
                // credential store this host will not open — reads as the
                // same sentence. Reading the pipes costs nothing on a path
                // that is already failing, and the process is reaped, so
                // neither read can block.
                panic!(
                    "the run exited ({status}) before it became controllable; \
                     last status: {last}; child stderr: {}; child stdout: {}",
                    drain(child.stderr.take()),
                    drain(child.stdout.take()),
                );
            }
            // The socket appears only once the run binds it, so a connect refusal
            // here is "not up yet", never a verdict.
            if socket.exists() && UnixStream::connect(socket).is_ok() {
                if let Some(result) = call(socket, "session/list", json!({})).get("result") {
                    last = result.clone();
                    let running = result["state"] == json!("running");
                    let settled = result["settledToolCalls"].as_u64().unwrap_or(0);
                    if running && settled >= 1 && project.join(SOCKET_INFLIGHT_FILE).exists() {
                        return result.clone();
                    }
                }
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        panic!("the run never reported a settled tool call while running; last status: {last}");
    }

    struct Finished {
        value: Value,
        stdout: String,
        status: std::process::ExitStatus,
    }

    fn finish(spawned: Spawned) -> Finished {
        let Spawned { mut child, _lane } = spawned;
        let mut stdout = String::new();
        child
            .stdout
            .take()
            .expect("piped stdout")
            .read_to_string(&mut stdout)
            .expect("read stdout");
        let mut stderr = String::new();
        child
            .stderr
            .take()
            .expect("piped stderr")
            .read_to_string(&mut stderr)
            .expect("read stderr");
        let status = child.wait().expect("wait for the owned headless child");
        let value = serde_json::from_str(stdout.trim()).unwrap_or_else(|error| {
            panic!("headless stdout was not one JSON value: {error}\n--- stdout ---\n{stdout}\n--- stderr ---\n{stderr}")
        });
        Finished {
            value,
            stdout,
            status,
        }
    }

    #[test]
    fn another_process_stops_a_live_run_and_no_later_tool_runs() {
        let project = socket_project_dir();
        let project = project.path();
        let mock_path = write_sleep_mock(project);
        let socket_home = socket_home();
        let socket = socket_path(&socket_home);
        let mut spawned = spawn_run(project, &mock_path, &socket);

        let status = wait_until_running(&socket, &mut spawned.child, project);
        let session_id = status["sessionId"]
            .as_str()
            .unwrap_or_else(|| panic!("a running run names its session: {status}"))
            .to_string();
        assert!(
            !session_id.is_empty(),
            "a running run names its session: {status}"
        );

        let stop = call(
            &socket,
            "session/cancel",
            json!({ "sessionId": session_id }),
        );
        assert_eq!(
            stop["result"]["delivery"],
            json!("accepted"),
            "the run must answer the stop only after handing the cancel to the VM: {stop}"
        );

        let run = finish(spawned);
        let value = &run.value;
        let order = super::accepted_stop_order(project, value);
        assert_eq!(
            std::fs::read_to_string(project.join(SOCKET_INFLIGHT_FILE)).unwrap(),
            "effect started"
        );

        let fired = value["control_events"]["fired"]
            .as_array()
            .unwrap_or_else(|| panic!("control_events.fired array: {}", run.stdout));
        assert_eq!(fired.len(), 1, "exactly one control fired: {}", run.stdout);
        assert_eq!(fired[0]["kind"], json!("stop"), "{}", run.stdout);
        assert_eq!(
            fired[0]["method"],
            json!("session/cancel"),
            "the remote stop sends the SAME frame the TUI sends on Esc: {}",
            run.stdout
        );
        assert_eq!(
            fired[0]["source"],
            json!("remote"),
            "the receipt must say the control came from another process, or a \
             declared control and a remote one are indistinguishable: {}",
            run.stdout
        );
        assert_eq!(
            value["control_events"]["unfired"],
            json!([]),
            "{}",
            run.stdout
        );
        assert_eq!(
            value["prompt_result"]["stopReason"],
            json!("cancelled"),
            "an accepted stop ends the turn as a cancellation, not end_turn: {}",
            run.stdout
        );
        assert_eq!(
            value["control_events"]["stop_accepted"],
            json!(true),
            "the named receipt requires both the fired stop and the cancelled prompt result: {}",
            run.stdout
        );
        assert_eq!(
            value["terminal"]["kind"],
            json!("user_cancelled"),
            "{}",
            run.stdout
        );
        assert_eq!(value["terminal"]["owner"], json!("user"), "{}", run.stdout);
        assert_eq!(
            value["terminal"]["reason"],
            json!("session/cancel"),
            "{}",
            run.stdout
        );
        assert_eq!(
            value["incomplete_reason"],
            json!("interrupted_remote_stop"),
            "a remotely stopped run must name that in its own result: {}",
            run.stdout
        );
        assert_eq!(value["completed"], json!(false), "{}", run.stdout);
        assert!(
            run.status.code().is_some_and(|code| code > 0),
            "a remotely stopped run must exit ordinarily, not signal death: {}\n{}",
            run.status,
            run.stdout
        );
        assert_eq!(
            value["terminal"], value["prompt_result"]["_meta"]["harn"]["terminal"],
            "the producer's complete typed terminal must survive projection: {}",
            run.stdout
        );

        // The load-bearing assertion. The receipt proves a frame went out; the
        // absent file proves no stale tool work continued past the stop.
        assert_fixture_write(project, SOCKET_FIRST_FILE, &run.stdout);
        assert!(
            !project.join(SOCKET_AFTER_SLEEP_FILE).exists(),
            "a later tool reached the workspace beyond accepted stop; order={order}: {}",
            run.stdout
        );
    }

    #[test]
    fn another_process_steers_a_live_run_and_the_text_reaches_the_next_turn() {
        let project = socket_project_dir();
        let project = project.path();
        let mock_path = write_steer_mock(project);
        let socket_home = socket_home();
        let socket = socket_path(&socket_home);
        let mut spawned = spawn_run(project, &mock_path, &socket);

        let status = wait_until_running(&socket, &mut spawned.child, project);
        let session_id = status["sessionId"]
            .as_str()
            .expect("session id")
            .to_string();

        let steer = call(
            &socket,
            "session/prompt",
            // Built by the shared protocol helper, not hand-written, so this test
            // cannot pass against a parser that reads a key no client writes.
            burin_tui_protocol::session_prompt_delivery_params(
                &session_id,
                burin_tui_protocol::PromptDelivery::Steer,
                vec![json!({ "type": "text", "text": STEER_TEXT })],
                Some("socket-steer-1"),
                None,
            ),
        );
        assert_eq!(
            steer["result"]["delivery"],
            json!("inserted"),
            "a steer is acknowledged once Harn inserted it, not when it was sent: {steer}"
        );
        assert_eq!(
            steer["result"]["messageId"],
            json!("socket-steer-1"),
            "Harn honored the controller's message id: {steer}"
        );

        let run = finish(spawned);
        let value = &run.value;
        assert_redirect_replaced_goal(value, &run.stdout);

        let fired = value["control_events"]["fired"]
            .as_array()
            .unwrap_or_else(|| panic!("control_events.fired array: {}", run.stdout));
        assert_eq!(fired.len(), 1, "exactly one control fired: {}", run.stdout);
        assert_eq!(
            fired[0]["method"],
            json!("session/prompt"),
            "{}",
            run.stdout
        );
        assert_eq!(fired[0]["source"], json!("remote"), "{}", run.stdout);
        assert_eq!(fired[0]["delivery"], json!("inserted"), "{}", run.stdout);
        assert_eq!(fired[0]["text"], json!(STEER_TEXT), "{}", run.stdout);

        assert_ne!(
            value["prompt_result"]["stopReason"],
            json!("cancelled"),
            "a steer must not cancel the turn: {}",
            run.stdout
        );

        // The real observable: this fixture row matches ONLY a prompt containing
        // the steered text, so the file exists if and only if the injected user
        // message reached the model.
        assert!(
            project.join(SOCKET_STEER_ACK_FILE).exists(),
            "the steered text never reached the model prompt: {}",
            run.stdout
        );
    }

    /// The model asks for two commands in one step, and the person's message
    /// arrives while the first runs. The second must not run, the model must be
    /// told so, and the message must reach it once. The `told` row
    /// matches only a prompt that carries both the refusal and the message.
    #[test]
    fn a_message_during_a_step_holds_back_the_rest_of_that_step() {
        let project = socket_project_dir();
        let project = project.path();
        write_control_verifier(project, &[SOCKET_FIRST_FILE]);
        let mut step = sleep_row("step", project);
        step["tool_calls"].as_array_mut().expect("calls").push(json!({
            "name": "run",
            "arguments": { "command": format!("python3 -c \"open('{SOCKET_HELD_FILE}', 'w').write('ran')\"") }
        }));
        let mut told = create_file_row("told", SOCKET_STEER_ACK_FILE);
        told["match"] = json!(format!("*Not run: the person sent a message*{STEER_TEXT}*"));
        let mock_path = write_mock(
            project,
            "llm-mock-socket-held.jsonl",
            &with_completion_judge(
                [
                    llm_mock_auxiliary_absorber(),
                    create_file_row("write-1", SOCKET_FIRST_FILE),
                    step,
                    told,
                    done_row("done"),
                ],
                "The socket fixture files were written.",
            ),
        );
        let socket_home = socket_home();
        let socket = socket_path(&socket_home);
        let mut spawned = spawn_run(project, &mock_path, &socket);
        let status = wait_until_running(&socket, &mut spawned.child, project);
        let steer = call(
            &socket,
            "session/prompt",
            burin_tui_protocol::session_prompt_delivery_params(
                status["sessionId"].as_str().expect("session id"),
                burin_tui_protocol::PromptDelivery::Steer,
                vec![json!({ "type": "text", "text": STEER_TEXT })],
                Some("socket-held-1"),
                None,
            ),
        );
        assert_eq!(steer["result"]["delivery"], json!("inserted"), "{steer}");

        let run = finish(spawned);
        assert!(
            !project.join(SOCKET_HELD_FILE).exists(),
            "a command ran although the person's message was waiting: {}",
            run.stdout
        );
        assert!(
            project.join(SOCKET_STEER_ACK_FILE).exists(),
            "the model was not told about the held command and the message: {}",
            run.stdout
        );
        let record = run.value["conversation_artifacts"]["run_record"]
            .as_str()
            .expect("run record");
        let record: Value =
            serde_json::from_slice(&std::fs::read(record).expect("read run record")).expect("JSON");
        let messages = record["transcript"]["messages"]
            .as_array()
            .expect("messages");
        let delivered = messages
            .iter()
            .filter(|message| {
                message["role"] == "user"
                    && [&message["content"], &message["content"][0]["text"]]
                        .iter()
                        .any(|text| text.as_str() == Some(STEER_TEXT))
            })
            .count();
        assert_eq!(delivered, 1, "the message is delivered once: {messages:?}");
    }

    /// A message to the main chat belongs to the main chat, also when a helper
    /// agent starts or works while it waits. One step reads a named pipe, which
    /// blocks until this test lets go, and then starts a helper. The message is
    /// accepted in between, so the helper's loop is the first to run after it.
    #[test]
    fn a_message_to_the_main_chat_is_not_taken_by_a_helper() {
        const HELPER_PROMPT: &str = "Subagent task";
        const TAKEN: &str = "HELPER READ THE MESSAGE";
        const NOT_TAKEN: &str = "HELPER SAW NO MESSAGE";
        let project = socket_project_dir();
        let project = project.path();
        write_control_verifier(project, &[SOCKET_FIRST_FILE]);
        let gate = project.join("gate");
        let name = std::ffi::CString::new(gate.to_str().expect("utf-8 path")).expect("path");
        assert_eq!(unsafe { libc::mkfifo(name.as_ptr(), 0o600) }, 0, "mkfifo");
        let helper_row = |id: &str, pattern: String, text: &str| {
            json!({ "id": id, "scope": "agent.main", "consume": "sticky", "match": pattern,
                "text": format!("<user_response>{text}</user_response><done>##DONE##</done>") })
        };
        let mut ack = create_file_row("main-read-it", SOCKET_STEER_ACK_FILE);
        ack["match"] = json!(format!("*{STEER_TEXT}*"));
        let mock_path = write_mock(
            project,
            "llm-mock-socket-helper.jsonl",
            &with_completion_judge(
                [
                    llm_mock_auxiliary_absorber(),
                    helper_row("taken", format!("*{HELPER_PROMPT}*{STEER_TEXT}*"), TAKEN),
                    helper_row("not-taken", format!("*{HELPER_PROMPT}*"), NOT_TAKEN),
                    create_file_row("write-1", SOCKET_FIRST_FILE),
                    json!({
                        "id": "step", "scope": "agent.main", "consume": "once", "match": "*",
                        "tool_calls": [
                            { "name": "run", "arguments": { "command": "cat gate" } },
                            { "name": "subagent", "arguments": { "task": "Describe the fixture files." } }
                        ]
                    }),
                    ack,
                    done_row("done"),
                ],
                "The socket fixture files were written.",
            ),
        );
        let socket_home = socket_home();
        let socket = socket_path(&socket_home);
        let spawned = spawn_run(project, &mock_path, &socket);
        // Opening to write returns once the command has opened the pipe to read.
        let (opened, ready) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let _ = opened.send(std::fs::OpenOptions::new().write(true).open(gate));
        });
        let hold = ready
            .recv_timeout(READY_TIMEOUT)
            .expect("the step never read the pipe")
            .expect("open the pipe");
        let session = call(&socket, "session/list", json!({}))["result"]["sessionId"].clone();
        // The answer comes only once the message is inserted, so it needs its own thread.
        let sender = {
            let socket = socket.clone();
            std::thread::spawn(move || {
                call(
                    &socket,
                    "session/prompt",
                    burin_tui_protocol::session_prompt_delivery_params(
                        session.as_str().expect("session id"),
                        burin_tui_protocol::PromptDelivery::Steer,
                        vec![json!({ "type": "text", "text": STEER_TEXT })],
                        Some("socket-helper-1"),
                        None,
                    ),
                )
            })
        };
        let deadline = Instant::now() + Duration::from_secs(20);
        while !super::control_order::has_accepted_steer(project) {
            assert!(Instant::now() < deadline, "the message was never accepted");
            std::thread::sleep(Duration::from_millis(50));
        }
        drop(hold);
        let steer = sender.join().expect("send the message");
        let run = finish(spawned);
        let helper_took_it = run.stdout.contains(TAKEN);
        assert!(
            helper_took_it || run.stdout.contains(NOT_TAKEN),
            "the helper never answered, so this run proves nothing: {}",
            run.stdout
        );
        let main_got_it = project.join(SOCKET_STEER_ACK_FILE).exists();
        assert!(
            main_got_it && !helper_took_it,
            "main chat got the message: {main_got_it}; helper took it: {helper_took_it}; \
             receipt: {steer}; run: {}",
            run.stdout
        );
    }

    #[test]
    fn a_socket_run_nobody_stops_writes_every_file() {
        // Negative control for both tests above. The same fixture and the same
        // bound socket, with no control sent, must complete normally. Without it, a
        // fixture that could never write the second file would make the stop test
        // pass for the wrong reason.
        let project = socket_project_dir();
        let project = project.path();
        let mock_path = write_sleep_mock(project);
        let socket_home = socket_home();
        let socket = socket_path(&socket_home);
        let mut spawned = spawn_run(project, &mock_path, &socket);

        let status = wait_until_running(&socket, &mut spawned.child, project);
        assert_eq!(
            status["remoteControlsAccepted"],
            json!(0),
            "no control was sent in this run: {status}"
        );

        let run = finish(spawned);
        assert!(
            run.status.success(),
            "the no-Stop control must complete normally: {}\n{}",
            run.status,
            run.stdout
        );
        assert_eq!(run.value["completed"], json!(true), "{}", run.stdout);
        assert_verifier_passed(&run.value, &run.stdout);
        assert_eq!(
            run.value["control_events"],
            Value::Null,
            "binding a socket nobody used must not fabricate a receipt: {}",
            run.stdout
        );
        assert_eq!(
            run.value["prompt_result"]["stopReason"],
            json!("end_turn"),
            "an uncontrolled run of this fixture ends normally: {}",
            run.stdout
        );
        assert_fixture_write(project, SOCKET_FIRST_FILE, &run.stdout);
        assert_fixture_write(project, SOCKET_AFTER_SLEEP_FILE, &run.stdout);
        assert!(
            !socket.exists(),
            "the run must unlink its control socket when it ends: {}",
            run.stdout
        );
    }

    mod checklist_retarget;
    mod coordinator_stop;
    mod forwarded_asks;
    mod path_rules;
    mod workers_pool;
}
