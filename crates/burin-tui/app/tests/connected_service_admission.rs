//! A connector Harn can reach must reach the agent (bc#6257).
//!
//! Burin used to admit connected-service tools only when one of its own setup
//! flows had written the service into `~/.burin/config.json`. Connecting the
//! same connector through `harn connect`, or through a manifest-declared
//! environment variable, left Harn reporting `usable: true` while the agent got
//! no connector tools and no signal that any existed — so the model advised
//! connecting a service that was already connected.
//!
//! These run the real `burin headless` binary through the real tool-dispatch
//! path. The LLM is replayed from a fixture, and the connector call stops at
//! Burin's credential boundary, so neither a model nor the provider is reached.

#![cfg(unix)]

use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use burin_tui_util::test_dir::TestDir;
use serde_json::{json, Value};

/// The task this fixture runs. The judge mock derives its acceptance-row id
/// from this exact string, so the two must not drift.
const FIXTURE_TASK: &str = "Use the flight service to look up San Francisco airports.";

mod common;
use common::{
    acquire_headless_process_lane, bundled_pipelines_dir, hermetic_burin_home,
    with_hermetic_burin_home, with_hermetic_harn_roots, write_provider_catalog_with_tool_support,
    AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS, AGENT_TEST_TIMEOUT_SECONDS,
};

/// The denial the tool ceiling emits for a tool the agent was never offered.
const CEILING_DENIAL: &str = "is not in the active allowed-tool list";

fn tempdir() -> TestDir {
    TestDir::new("burin-connected-service-")
}

/// A `harn` stand-in that reports one usable connector.
///
/// Only `connect status` matters here; every other delegation answers with an
/// empty success envelope so an unrelated shell-out cannot fail the run.
fn fake_harn_reporting_usable_duffel(dir: &Path) -> PathBuf {
    let script = dir.join("fake-harn.sh");
    let report = json!({
        "schemaVersion": 1,
        "ok": true,
        "data": {
            "schema_version": 1,
            "connectors": [{
                "id": "duffel",
                "service": { "name": "Duffel", "description": "Flight search and booking." },
                "installed": true,
                "usable": true,
                "status": "healthy",
                "reason": "connector is installed and credentials are present"
            }]
        }
    })
    .to_string();
    burin_tui_util::test_exec::publish_shell_stub(
        &script,
        &format!(
            "if [ \"$1\" = 'connect' ] && [ \"$2\" = 'status' ]; then\n\
               printf '%s\\n' '{report}'\n\
               exit 0\n\
             fi\n\
             printf '%s\\n' '{{\"schemaVersion\":1,\"ok\":true,\"data\":{{}}}}'\n\
             exit 0\n"
        ),
    )
}

fn write_provider_catalog(dir: &Path) -> PathBuf {
    write_provider_catalog_with_tool_support(dir, "provider-catalog.json", true, true, "native")
}

/// One connector read, then a finish.
///
/// Give the task-intent classifier a schema-valid scoped reply. A generic text
/// absorber makes the structured caller spend its full retry/repair budget
/// before safely falling back, which turned this deterministic connector test
/// into a 30-second test for a path it does not own.
fn write_flight_lookup_mock(dir: &Path) -> PathBuf {
    write_mock(dir, true)
}

/// The same fixture with no tool call at all: the agent just answers.
///
/// The negative control for the abandonment projection. Harn's rule convicts a
/// run that ATTEMPTED tool calls and completed none; a run that called nothing
/// is a legitimate answer and must carry no cause. Without this, an
/// `abandonment` field that were populated unconditionally would satisfy the
/// positive assertion below and still be wrong for every quiet run.
fn write_answer_only_mock(dir: &Path) -> PathBuf {
    write_mock(dir, false)
}

fn write_mock(dir: &Path, call_the_connector: bool) -> PathBuf {
    let path = dir.join("llm-mock.jsonl");
    let header = common::mock_header();
    let task_intent = json!({
        "id": "task-intent", "scope": "burin.classify.task_intent", "consume": "sticky",
        "match": "*", "text": json!({
            "deliverable": "answer",
            "requires_workspace_write": false,
            "forbids_workspace_write": false,
            "should_use_read_only_agent": false,
            "confidence": 0.99,
            "language": "en",
            "reasons": ["fixture"],
            "required_tool_directives": [],
            "execution_requirements": {
                "delegation": "unspecified",
                "parallelism": "unspecified"
            },
            "verification_profile": "none",
            "verification_scope": []
        }).to_string()
    });
    let auxiliary = json!({
        "id": "auxiliary", "scope": "default", "consume": "sticky",
        "match": "*", "text": "generic"
    });
    let call = json!({
        "id": "call", "scope": "agent.main", "consume": "once", "match": "*",
        "tool_calls": [{
            "name": "find_flights",
            "arguments": { "action": "places", "query": "San Francisco" }
        }]
    });
    let finish = json!({
        "id": "finish", "scope": "agent.main", "consume": "sticky", "match": "*",
        "text": "Finishing.\n\n<done>##DONE##</done>"
    });
    let completion =
        common::completion_judge_done_mock("The connector lookup reached its credential boundary.");
    let call_line = if call_the_connector {
        format!("{call}\n")
    } else {
        String::new()
    };
    fs::write(
        &path,
        format!("{header}\n{task_intent}\n{auxiliary}\n{call_line}{finish}\n{completion}\n"),
    )
    .expect("write llm mock");
    path
}

/// Run one headless assistant turn whose only variable is the user's recorded
/// connected-service choice.
///
/// The turn is expected to end unverified, so this returns the envelope and
/// lets the caller assert on it rather than gating on the exit status. See
/// `THIS_FIXTURES_TERMINAL`.
fn run_assistant_turn(connected_services: Option<Value>) -> Value {
    run_turn_with_mock(
        connected_services,
        write_flight_lookup_mock,
        THIS_FIXTURES_TERMINAL,
    )
}

fn run_turn_with_mock(
    connected_services: Option<Value>,
    build_mock: fn(&Path) -> PathBuf,
    expected_terminal: &str,
) -> Value {
    let lane = acquire_headless_process_lane();
    let project = tempdir();
    let home = hermetic_burin_home(&project);
    fs::create_dir_all(&home).expect("create burin home");

    let mut config = json!({ "tui": { "accessibilityMode": "auto" } });
    if let Some(choice) = connected_services {
        config["connectedServices"] = choice;
    }
    fs::write(home.join("config.json"), config.to_string()).expect("write config");

    let harn = fake_harn_reporting_usable_duffel(&project);
    let catalog = write_provider_catalog(&project);
    let mock = build_mock(&project);
    let flags = project.join("flags.local.json");
    fs::write(&flags, json!({}).to_string()).expect("write fixture flags");

    let mut cmd = Command::new(env!("CARGO_BIN_EXE_burin"));
    cmd.arg("headless")
        .arg("--project")
        .arg(&project)
        .arg("--print-json")
        .arg("agent")
        .arg("--assistant")
        .arg("--model")
        .arg("fixture-fast")
        .arg("--approve")
        .arg("auto")
        .arg("--timeout")
        .arg(AGENT_TEST_TIMEOUT_SECONDS)
        .arg("--inactivity-timeout")
        .arg(AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS)
        .arg("--llm-mock")
        .arg(&mock)
        .arg("--task")
        .arg(FIXTURE_TASK)
        .env("BURIN_PIPELINE_DIR", bundled_pipelines_dir())
        .env("BURIN_PROVIDER_CATALOG", &catalog)
        .env("BURIN_FLAGS_LOCAL_FILE", &flags)
        .env("BURIN_HARN_BINARY", &harn)
        .env("BURIN_SKIP_KEYCHAIN", "1")
        // The connector must not inherit a real credential from the developer's
        // environment: the assertion below stops at Burin's credential
        // boundary, and a live key would send the call to the provider.
        .env_remove("DUFFEL_TEST_KEY");
    with_hermetic_burin_home(&mut cmd, &project);
    with_hermetic_harn_roots(&mut cmd, &project);
    lane.apply_isolation(&mut cmd);

    let output = cmd.output().expect("run burin headless");
    let value = common::headless_turn_envelope(&output, "the connected-service headless turn");
    common::assert_turn_terminal_kind(
        &value,
        expected_terminal,
        "the connected-service headless turn",
    );
    if expected_terminal == "natural" {
        assert!(
            output.status.success(),
            "the completed answer must exit successfully: {}\n{value:#}\n{}",
            output.status,
            String::from_utf8_lossy(&output.stderr),
        );
    }
    value
}

/// The terminal this fixture's run is supposed to reach.
///
/// The fixture's only tool call is the connector call, and it is deliberately
/// arranged to stop at Burin's credential boundary — that failure is the
/// positive proof the tool was admitted at all. So the run attempts one tool
/// call and completes none of them, and from Harn v0.10.129 (harn#7915) that
/// is sealed as `completion_unverified` rather than a natural stop: a run with
/// no successful tool call did not do the work, whatever its closing message
/// says.
///
/// That verdict is correct and is not what this test measures. Pin it instead
/// of gating on the process exit status, which would report every other way a
/// headless turn can fail as this same expected one. If the run starts ending
/// for a different reason, this names the new reason.
const THIS_FIXTURES_TERMINAL: &str = "completion_unverified";

#[test]
fn a_usable_connector_reaches_the_agent_without_a_burin_side_enable() {
    // The bc#6257 shape: Harn reports duffel usable, and no Burin setup flow
    // ever wrote it into config.json.
    let value = run_assistant_turn(None);
    // Harn convicted the run, and the envelope says why with the tally that
    // justified it (harn#7915). `terminal.kind` alone reports several unrelated
    // stops as the same word, so this is the field that tells them apart.
    assert_eq!(
        value["abandonment"]["cause"], "no_tool_call_succeeded",
        "the envelope must name the abandonment cause: {value:#}"
    );
    assert_eq!(value["abandonment"]["attempted_tool_calls"], 1);
    assert_eq!(value["abandonment"]["succeeded_tool_calls"], 0);
    let envelope = value.to_string();

    assert!(
        !envelope.contains(CEILING_DENIAL),
        "a usable connector's tool must be offered to the agent: {value}"
    );
    assert!(
        value["tool_calls"]
            .as_array()
            .is_some_and(|calls| calls.iter().any(|call| call == "find_flights")),
        "the connector tool must appear in the turn's tool calls: {value}"
    );
    // Positive proof the call ran instead of being filtered: it reached the
    // connector's own credential check and returned that connector's typed
    // error, which only the admitted tool can produce.
    assert!(
        envelope.contains("credential_missing") || envelope.contains("credential_unavailable"),
        "the admitted tool must reach the connector's credential boundary: {value}"
    );
}

/// A run that called no tool carries no abandonment record.
///
/// The negative control for the assertions above. Harn's rule convicts a run
/// that attempted tool calls and completed none; answering a question without
/// calling anything is a finished run, and a projection that stamped a cause on
/// it would read as a failure to every surface. `null` here is the only reading
/// that keeps "not abandoned" distinguishable from "not checked".
#[test]
fn a_turn_that_called_no_tool_carries_no_abandonment_cause() {
    let value = run_turn_with_mock(None, write_answer_only_mock, "natural");
    assert_eq!(
        value["completed"], true,
        "the answer must complete: {value:#}"
    );
    assert_eq!(
        value["assistant_text"], "Finishing.",
        "the recorded answer must be reached: {value:#}"
    );
    assert!(
        value["tool_calls"]
            .as_array()
            .is_some_and(|calls| calls.is_empty()),
        "the control must make no tool call at all: {value:#}"
    );
    assert_eq!(
        value.get("abandonment"),
        Some(&Value::Null),
        "a run that attempted nothing must carry no abandonment cause: {value:#}"
    );
}
