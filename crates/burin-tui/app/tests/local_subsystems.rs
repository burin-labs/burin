//! End-to-end parity tests for the local-subsystem headless subcommands
//! ported off `Stub` in the #1379 follow-up: `channels` and `workflow`.
//!
//! These mirror `harn_delegation.rs`: they drive the real `burin headless`
//! binary, either against canonical session-store fixtures (channels needs no
//! harn process for list/inspect) or against a fake `harn` shell
//! script (channels `emit` + workflow `orchestrator` reads), and assert the
//! output shape matches the TS dispatcher contract in
//! `tui/src/headless/index.test.ts` + the `util/channels.ts` / `workflow-*.ts`
//! source of truth.

#![cfg(unix)]

use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use burin_tui_util::test_dir::TestDir;
use harn_session_store::{
    AppendEvent, CreateSession, SessionEventKind, SessionStore, SqliteSessionStore,
};
use serde_json::{json, Value};

/// Run the `burin headless` binary, returning (stdout JSON, exit code).
fn run_headless(project: &Path, args: &[&str]) -> (Value, i32) {
    run_headless_env(project, args, &[])
}

/// As [`run_headless`], with extra env vars (e.g. `BURIN_HARN_BINARY`).
fn run_headless_env(project: &Path, args: &[&str], env: &[(&str, &Path)]) -> (Value, i32) {
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_burin"));
    cmd.arg("headless")
        .arg("--project")
        .arg(project)
        .arg("--print-json")
        .args(args)
        .env("HARN_STATE_DIR", project.join(".harn"));
    for (key, value) in env {
        cmd.env(key, value);
    }
    let output = cmd.output().expect("run burin headless");
    let stdout = String::from_utf8_lossy(&output.stdout);
    let value: Value = serde_json::from_str(stdout.trim())
        .unwrap_or_else(|e| panic!("stdout not JSON: {e}\n---\n{stdout}"));
    (value, output.status.code().unwrap_or(-1))
}

fn tempdir() -> TestDir {
    TestDir::new("burin-local-")
}

/// Write one canonical session with an emit + match receipt on "deploys".
fn write_canonical_channel_session(project: &Path, id: &str) {
    let store = SqliteSessionStore::open(project.join(".harn/session-store.sqlite"))
        .expect("open session store");
    let project_scope = project
        .canonicalize()
        .expect("canonical project root")
        .to_string_lossy()
        .into_owned();
    let runtime = tokio::runtime::Runtime::new().expect("runtime");
    runtime.block_on(async {
        store
            .create(CreateSession {
                id: Some(id.to_string()),
                title: Some("t".to_string()),
                project_scope: Some(project_scope),
                ..CreateSession::default()
            })
            .await
            .expect("create session");
        store
            .append(
                id,
                AppendEvent::new(
                    SessionEventKind::Custom {
                        custom_type: "channel_emit_receipt".to_string(),
                    },
                    json!({
                    "eventId": "evt-aaaa1111",
                    "nameResolved": "deploys",
                    "topic": "channels.tenant.t1.deploys",
                    "scope": "tenant",
                    "scopeId": "t1",
                    "payloadHash": "sha256:deadbeef",
                    "payload": { "service": "api" },
                    "emittedBy": "agent-x",
                    "emittedAtISO": "2026-05-01T00:01:00.000Z",
                    "inserted": true,
                    "createdAt": 1000
                    }),
                ),
            )
            .await
            .expect("append emit");
        store
            .append(
                id,
                AppendEvent::new(
                    SessionEventKind::Custom {
                        custom_type: "channel_match_receipt".to_string(),
                    },
                    json!({
                    "eventId": "evt-aaaa1111",
                    "triggerId": "trig-deploy",
                    "bindingKey": "bind-1",
                    "nameResolved": "deploys",
                    "scope": "tenant",
                    "scopeId": "t1",
                    "matchedAtISO": "2026-05-01T00:02:00.000Z",
                    "handlerKind": "pipeline",
                    "handlerResultKind": "ok",
                    "createdAt": 2000
                    }),
                ),
            )
            .await
            .expect("append match");
    });
}

/// Fake `harn` that records argv to `<dir>/capture.txt` and prints `envelope`.
fn fake_harn(dir: &Path, envelope: &str) -> PathBuf {
    let capture = dir.join("capture.txt");
    let script = dir.join("harn");
    let body = format!(
        ": > '{capture}'\n\
         for a in \"$@\"; do printf 'ARG:%s\\n' \"$a\" >> '{capture}'; done\n\
         printf '%s\\n' '{envelope}'\n",
        capture = capture.display(),
        envelope = envelope,
    );
    burin_tui_util::test_exec::publish_shell_stub(&script, &body)
}

fn fake_import_pack_harn(dir: &Path) -> PathBuf {
    let capture = dir.join("capture.txt");
    let script = dir.join("harn-import-pack");
    let body = format!(
        "for a in \"$@\"; do printf 'ARG:%s\\n' \"$a\" >> '{capture}'; done\n\
         printf 'END\\n' >> '{capture}'\n\
         case \"$*\" in\n\
         *\"workflow preview\"*)\n\
           printf '%s\\n' '{{\"schemaVersion\":1,\"ok\":true,\"data\":{{\"bundle_id\":\"demo-pack\",\"bundle_version\":\"1.0.0\",\"workflow_id\":\"demo\",\"workflow_version\":4,\"graph_digest\":\"blake3:fedcba9876543210\",\"validation\":{{\"valid\":true}},\"triggers\":[{{}}],\"connectors\":[],\"nodes\":[{{}},{{}}],\"edges\":[{{}}]}}}}'\n\
           ;;\n\
         *\"workflow run\"*)\n\
           receipt=''\n\
           previous=''\n\
           for arg in \"$@\"; do\n\
             if [ \"$previous\" = '--receipt-out' ]; then receipt=\"$arg\"; fi\n\
             previous=\"$arg\"\n\
           done\n\
           mkdir -p \"$(dirname \"$receipt\")\"\n\
           printf '%s\\n' '{{\"schemaVersion\":1,\"ok\":true,\"data\":{{\"status\":\"completed\",\"run_id\":\"run-headless\",\"executed_nodes\":[{{}}]}}}}' > \"$receipt\"\n\
           printf '%s\\n' '{{\"schemaVersion\":1,\"ok\":true,\"data\":{{\"status\":\"completed\",\"run_id\":\"run-headless\",\"executed_nodes\":[{{}}]}}}}'\n\
           ;;\n\
         *) exit 64 ;;\n\
         esac\n",
        capture = capture.display(),
    );
    burin_tui_util::test_exec::publish_shell_stub(&script, &body)
}

fn captured_argv(dir: &Path) -> Vec<String> {
    let text = fs::read_to_string(dir.join("capture.txt")).unwrap_or_default();
    text.lines()
        .filter_map(|l| l.strip_prefix("ARG:"))
        .map(str::to_string)
        .collect()
}

// ---- import-pack -----------------------------------------------------------

#[test]
fn import_pack_runs_shared_harnpack_flow() {
    let dir = tempdir();
    fs::write(dir.join("fixture.harnpack"), "pack").expect("pack");
    let harn = fake_import_pack_harn(&dir);
    let burin_home = dir.join("burin-home");
    let (value, code) = run_headless_env(
        &dir,
        &["import-pack", "fixture.harnpack", "--remember-unsigned"],
        &[("BURIN_HARN_BINARY", &harn), ("BURIN_HOME", &burin_home)],
    );
    assert_eq!(code, 0, "{value}");
    assert_eq!(value["bundle_id"], "demo-pack");
    assert_eq!(value["run_id"], "run-headless");
    assert_eq!(value["receipt_status"], "completed");
    assert_eq!(value["unsigned_remembered"], true);
    assert!(dir
        .join(".burin/receipts/harnpack-demo-pack-fedcba987654.json")
        .is_file());
    let argv = captured_argv(&dir);
    assert!(argv
        .windows(2)
        .any(|window| window[0] == "workflow" && window[1] == "preview"));
    assert!(argv
        .windows(2)
        .any(|window| window[0] == "workflow" && window[1] == "run"));
}

// ---- channels --------------------------------------------------------------

#[test]
fn channels_list_json_reads_canonical_session() {
    let dir = tempdir();
    write_canonical_channel_session(&dir, "sess-1");
    let (value, code) = run_headless(&dir, &["channels", "list", "--json"]);
    assert_eq!(code, 0);
    assert_eq!(value["session_id"], json!("sess-1"));
    let channels = value["channels"].as_array().expect("channels array");
    assert_eq!(channels.len(), 1);
    assert_eq!(channels[0]["channel"], json!("deploys"));
    assert_eq!(channels[0]["emits"], json!(1));
    assert_eq!(channels[0]["matches"], json!(1));
    assert_eq!(channels[0]["subscribers"], json!(["trig-deploy"]));
    assert_eq!(value["events"].as_array().expect("events").len(), 2);

    let other_state = dir.join("other-state");
    let (other, code) = run_headless_env(
        &dir,
        &["channels", "list", "--json"],
        &[("HARN_STATE_DIR", &other_state)],
    );
    assert_ne!(code, 0);
    assert!(
        other["error"]
            .as_str()
            .expect("missing-session error")
            .contains("No saved conversation sessions"),
        "{other}"
    );
}

#[test]
fn channels_list_text_renders_table() {
    let dir = tempdir();
    write_canonical_channel_session(&dir, "sess-1");
    let (value, code) = run_headless(&dir, &["channels"]);
    assert_eq!(code, 0);
    let stdout = value["stdout"].as_str().expect("stdout");
    assert!(stdout.contains("CHANNEL EMITS MATCHES FANOUT SUBSCRIBERS LAST"));
    assert!(stdout.contains("deploys"));
}

#[test]
fn channels_inspect_event_by_prefix() {
    let dir = tempdir();
    write_canonical_channel_session(&dir, "sess-1");
    let (value, code) = run_headless(&dir, &["channels", "inspect", "evt-aaaa", "--json"]);
    assert_eq!(code, 0);
    assert_eq!(value["session_id"], json!("sess-1"));
    // Matches an event (has eventId), not a channel summary (which has "recent").
    assert_eq!(value["match"]["eventId"], json!("evt-aaaa1111"));
    assert!(value["match"].get("recent").is_none());
}

#[test]
fn channels_inspect_channel_summary() {
    let dir = tempdir();
    write_canonical_channel_session(&dir, "sess-1");
    let (value, code) = run_headless(&dir, &["channels", "inspect", "deploys", "--json"]);
    assert_eq!(code, 0);
    // Whole-channel match carries the summary shape (`recent`, `emits`).
    assert_eq!(value["match"]["channel"], json!("deploys"));
    assert_eq!(value["match"]["emits"], json!(1));
    assert!(value["match"].get("recent").is_some());
}

#[test]
fn channels_no_sessions_is_error() {
    let dir = tempdir();
    let (value, code) = run_headless(&dir, &["channels", "list"]);
    assert_eq!(code, 1);
    assert!(value["error"]
        .as_str()
        .unwrap()
        .contains("No saved conversation sessions"));
}

#[test]
fn channels_inspect_requires_handle() {
    let dir = tempdir();
    let (value, code) = run_headless(&dir, &["channels", "inspect"]);
    // Clap rejects the missing positional before the channel handler runs.
    assert_eq!(code, 2);
    let error = value["error"].as_str().unwrap();
    assert!(error.contains("required arguments"), "{error}");
    assert!(error.contains("<HANDLE>"), "{error}");
}

#[test]
fn channels_emit_delegates_to_harn_run_e() {
    let dir = tempdir();
    // emit_channel receipt as a harn `run --json` result event.
    let envelope = r#"{"ok":true,"data":{"event_type":"result","value":{"nameResolved":"deploys","eventId":"evt-z","inserted":true}},"error":null,"warnings":[]}"#;
    let harn = fake_harn(&dir, envelope);
    let (value, code) = run_headless_env(
        &dir,
        &[
            "channels",
            "emit",
            "deploys",
            "--payload",
            r#"{"k":1}"#,
            "--json",
        ],
        &[("BURIN_HARN_BINARY", &harn)],
    );
    assert_eq!(code, 0);
    let argv = captured_argv(&dir);
    // `harn run --json -e "<expr>" -- deploys {"k":1}`.
    assert_eq!(argv[0], "run");
    assert_eq!(argv[1], "--json");
    assert_eq!(argv[2], "-e");
    assert!(argv[3].contains("emit_channel(argv[0], payload)"));
    assert_eq!(argv[4], "--");
    assert_eq!(argv[5], "deploys");
    assert_eq!(argv[6], r#"{"k":1}"#);
    // Receipt unwrapped into `{ receipt }`.
    assert_eq!(value["receipt"]["nameResolved"], json!("deploys"));
}

#[test]
fn channels_emit_text_formats_receipt() {
    let dir = tempdir();
    let envelope = r#"{"ok":true,"data":{"event_type":"result","value":{"nameResolved":"deploys","eventId":"evt-z","inserted":true}},"error":null,"warnings":[]}"#;
    let harn = fake_harn(&dir, envelope);
    let (value, code) = run_headless_env(
        &dir,
        &["channels", "emit", "deploys", "--payload", "{}"],
        &[("BURIN_HARN_BINARY", &harn)],
    );
    assert_eq!(code, 0);
    assert_eq!(value["stdout"], json!("Emitted deploys, evt-z, inserted"));
}

// ---- workflow --------------------------------------------------------------

#[test]
fn workflow_without_supervisor_token_is_usage_error() {
    let dir = tempdir();
    // Mirrors index.test.ts: `workflow list` (no `supervisor`) -> exit 2.
    let (value, code) = run_headless(&dir, &["workflow", "list"]);
    assert_eq!(code, 2);
    assert!(
        value["error"]
            .as_str()
            .unwrap()
            .contains("unrecognized subcommand 'list'"),
        "{value}"
    );
}

#[test]
fn workflow_supervisor_help_lists_actions() {
    let dir = tempdir();
    let (value, code) = run_headless(&dir, &["workflow", "supervisor"]);
    assert_eq!(code, 0);
    assert_eq!(value["actions"].as_array().expect("actions").len(), 5);
    assert!(value["usage"].as_str().unwrap().contains("drain-dlq"));
}

#[test]
fn workflow_supervisor_list_without_harn_toml_is_unavailable() {
    let dir = tempdir();
    let (value, code) = run_headless(&dir, &["workflow", "supervisor", "list"]);
    assert_eq!(code, 2);
    assert!(value["error"].as_str().unwrap().contains("no harn.toml"));
}

#[test]
fn workflow_supervisor_list_aggregates_orchestrator_reads() {
    let dir = tempdir();
    // harn.toml gates the orchestrator target.
    fs::write(dir.join("harn.toml"), "[project]\n").expect("write harn.toml");
    // The fake harn returns the same JSON for every orchestrator call; our
    // aggregator reads `bindings`/`recent_dispatches`/`entries`/etc out of it.
    let payload = r#"{"bindings":[{"id":"b1","provider":"github","kind":"pr","state":"active","placement":{"loop":"laptop","verify":"cloud:fly","inference":"cloud:fireworks"},"metrics":{"received":3,"dispatched":2,"failed":0,"dlq":0,"in_flight":1}}],"recent_dispatches":[{"event_id":"e1","trigger_id":"b1","status":"ok","placement":{"loop":"customer-node:acme","verify":"cloud:fly"}}],"entries":[],"worker_queues":[{"queue":"default","ready":2,"in_flight":1,"placement":{"loop":"customer-node:edge"}}]}"#;
    let harn = fake_harn(&dir, payload);
    let (value, code) = run_headless_env(
        &dir,
        &["workflow", "supervisor", "list"],
        &[("BURIN_HARN_BINARY", &harn)],
    );
    assert_eq!(code, 0);
    assert_eq!(value["action"], json!("list"));
    let state = &value["state"];
    assert_eq!(state["summary"]["active"], json!(1));
    assert_eq!(state["summary"]["scheduled"], json!(1));
    assert_eq!(state["bindings"].as_array().expect("bindings").len(), 1);
    assert_eq!(state["bindings"][0]["id"], json!("b1"));
    assert_eq!(state["bindings"][0]["metrics"]["received"], json!(3));
    assert_eq!(state["bindings"][0]["placement"]["loop"], json!("laptop"));
    assert_eq!(
        state["bindings"][0]["placement"]["inference"],
        json!("cloud:fireworks")
    );
    assert_eq!(state["runs"][0]["event_id"], json!("e1"));
    assert_eq!(
        state["runs"][0]["placement"]["loop"],
        json!("customer-node:acme")
    );
    assert_eq!(state["worker_queues"][0]["queue"], json!("default"));
    assert_eq!(
        state["worker_queues"][0]["placement"]["loop"],
        json!("customer-node:edge")
    );
    // Verify the last orchestrator call argv carries the common flags.
    let argv = captured_argv(&dir);
    assert!(argv.contains(&"orchestrator".to_string()));
    assert!(argv.contains(&"--config".to_string()));
    assert!(argv.contains(&"harn.toml".to_string()));
    assert!(argv.contains(&"--state-dir".to_string()));
    assert!(argv.contains(&".harn/orchestrator".to_string()));
}

#[test]
fn workflow_supervisor_status_missing_id_is_usage_error() {
    let dir = tempdir();
    fs::write(dir.join("harn.toml"), "[project]\n").expect("write harn.toml");
    let (value, code) = run_headless(&dir, &["workflow", "supervisor", "status"]);
    assert_eq!(code, 2);
    let error = value["error"].as_str().unwrap();
    assert!(
        error.contains("required arguments") && error.contains("<ID>"),
        "{value}"
    );
}

#[test]
fn workflow_supervisor_catchup_dry_run() {
    let dir = tempdir();
    fs::write(dir.join("harn.toml"), "[project]\n").expect("write harn.toml");
    let harn = fake_harn(&dir, r#"{"recovered":0}"#);
    let (value, code) = run_headless_env(
        &dir,
        &["workflow", "supervisor", "catchup"],
        &[("BURIN_HARN_BINARY", &harn)],
    );
    assert_eq!(code, 0);
    assert_eq!(value["action"], json!("catchup"));
    assert_eq!(value["mode"], json!("dry-run"));
    let argv = captured_argv(&dir);
    assert!(argv.contains(&"recover".to_string()));
    assert!(argv.contains(&"--dry-run".to_string()));
    assert!(argv.contains(&"--envelope-age".to_string()));
}
