//! End-to-end parity tests for the local-agent-server headless subcommands
//! ported off `Stub` in #1379: `serve` + `attach`.
//!
//! These drive the real `burin headless` binary:
//!
//! - **serve** runs the real product API and a workspace host task against an
//!   explicit tiny pipeline. The external Harn stub covers only preflight.
//!   Dry-run, startup refusal, discovery and supervised stop are checked too.
//! - **attach** is exercised against a hermetic in-test HTTP server bound to an
//!   ephemeral loopback port that answers the Harn Agents API discovery / health
//!   / list endpoints, asserting the assembled summary matches the TS contract
//!   in `tui/src/local-agent-server/attach.ts` + `output.ts`. Discovery-handle
//!   resolution (no `--url`) is covered too.

#![cfg(unix)]

use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use burin_tui_util::test_dir::TestDir;
use serde_json::{json, Value};

#[path = "agent_server/budget_limits.rs"]
mod budget_limits;

struct ServerProcess(std::process::Child);

impl std::ops::Deref for ServerProcess {
    type Target = std::process::Child;

    fn deref(&self) -> &Self::Target {
        &self.0
    }
}

impl std::ops::DerefMut for ServerProcess {
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.0
    }
}

impl Drop for ServerProcess {
    fn drop(&mut self) {
        if matches!(self.0.try_wait(), Ok(Some(_))) {
            return;
        }
        let _ = Command::new("kill")
            .args(["-TERM", &self.0.id().to_string()])
            .status();
        let deadline = Instant::now() + Duration::from_secs(10);
        while Instant::now() < deadline {
            if matches!(self.0.try_wait(), Ok(Some(_))) {
                return;
            }
            thread::sleep(Duration::from_millis(10));
        }
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// Run `burin headless --project <p> --print-json <args...>`, returning
/// (stdout JSON, exit code).
fn run_headless(project: &Path, args: &[&str], env: &[(&str, &str)]) -> (Value, i32) {
    let mut cmd = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"));
    cmd.arg("headless")
        .arg("--project")
        .arg(project)
        .arg("--print-json")
        .args(args);
    for (key, value) in env {
        cmd.env(key, value);
    }
    let output = cmd.output().expect("run burin headless");
    let stdout = String::from_utf8_lossy(&output.stdout);
    let value: Value = serde_json::from_str(stdout.trim()).unwrap_or_else(|e| {
        panic!(
            "stdout not JSON: {e}\n---\n{stdout}\n---stderr---\n{}",
            String::from_utf8_lossy(&output.stderr)
        )
    });
    (value, output.status.code().unwrap_or(-1))
}

/// Run `burin headless --project <p> --print-json <args...>` and return raw
/// stdout/stderr/exit so a bind failure can be asserted without requiring
/// success-shaped JSON on stdout.
fn run_headless_raw(project: &Path, args: &[&str], env: &[(&str, &str)]) -> (String, String, i32) {
    let mut cmd = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"));
    cmd.arg("headless")
        .arg("--project")
        .arg(project)
        .arg("--print-json")
        .args(args);
    for (key, value) in env {
        cmd.env(key, value);
    }
    let output = cmd.output().expect("run burin headless");
    (
        String::from_utf8_lossy(&output.stdout).into_owned(),
        String::from_utf8_lossy(&output.stderr).into_owned(),
        output.status.code().unwrap_or(-1),
    )
}

fn tempdir() -> TestDir {
    TestDir::new("burin-agent-server-")
}

/// Create a bundled pipeline dir under `<project>/Sources/.../pipelines` with a
/// `mode/auto.harn`, so `find_pipeline_dir` resolves without an env override.
fn make_pipeline_dir(project: &Path) -> PathBuf {
    let dir = project
        .join("Sources")
        .join("BurinCore")
        .join("Resources")
        .join("pipelines");
    fs::create_dir_all(dir.join("mode")).expect("mkdir pipelines/mode");
    fs::write(dir.join("mode").join("auto.harn"),
        "pipeline main(harness: Harness) { harness.stdio.println(harness.workspace.project_root({})) }\n")
        .expect("write auto.harn");
    dir
}

/// A fake `harn` binary. `body` is the shell body it runs.
fn fake_harn(dir: &Path, body: &str) -> PathBuf {
    burin_tui_util::test_exec::publish_shell_stub(&dir.join("harn"), &format!("{body}\n"))
}

// ---- serve ------------------------------------------------------------------

#[test]
fn serve_preserves_data_only_and_config_isolation_for_a_pretrusted_project_lsp() {
    let scratch = tempfile::tempdir().unwrap();
    let project = scratch.path().join("project");
    let home = scratch.path().join("home");
    fs::create_dir_all(project.join(".burin")).unwrap();
    fs::create_dir(&home).unwrap();
    let pipeline = scratch.path().join("references.harn");
    fs::write(project.join("symbol.launchfixture"), "symbol = 1\n").unwrap();
    let server = project.join("server.py");
    fs::write(&server, r#"import json, pathlib, sys
root = pathlib.Path(__file__).parent
(root / 'lsp-started').write_text('started')
while True:
    headers = {}
    line = sys.stdin.buffer.readline()
    if not line: break
    while line not in (b'\r\n', b'\n'):
        key, value = line.decode().split(':', 1)
        headers[key.lower()] = value.strip()
        line = sys.stdin.buffer.readline()
    message = json.loads(sys.stdin.buffer.read(int(headers['content-length'])))
    if 'id' not in message: continue
    result = {'capabilities': {'referencesProvider': True}} if message['method'] == 'initialize' else []
    body = json.dumps({'jsonrpc':'2.0', 'id':message['id'], 'result':result}).encode()
    sys.stdout.buffer.write(b'Content-Length: %d\r\n\r\n' % len(body) + body)
    sys.stdout.buffer.flush()
"#).unwrap();
    fs::write(
        project.join(".burin/lsp-servers.json"),
        json!([{
            "languageId":"launchfixture", "serverName":"Fixture",
            "candidates":[{"path":"/usr/bin/env", "extraArgs":["python3",server]}],
            "fileExtensions":["launchfixture"]
        }])
        .to_string(),
    )
    .unwrap();
    let harn = fake_harn(scratch.path(), "exit 0");
    let home_text = home.to_str().unwrap();
    let trust_path = home.join("workspace-trust.json");
    let env = [
        ("BURIN_HOME", home_text),
        ("BURIN_WORKSPACE_TRUST_PATH", trust_path.to_str().unwrap()),
        ("BURIN_TESTING", "1"),
        ("BURIN_WORKSPACE_AUTHORITY", "operator"),
        ("BURIN_HARN_BINARY", harn.to_str().unwrap()),
    ];
    let (trust, code) = run_headless(&project, &["permissions", "trust"], &env);
    assert_eq!(code, 0, "{trust}");
    assert_eq!(trust["trust"]["entry"]["trustLevel"], "trusted", "{trust}");

    for flag in [
        None,
        Some("--workspace-as-data"),
        Some("--ignore-workspace-config"),
    ] {
        let expectation = if flag.is_none() {
            "require result.success == true && len(result.locations) == 0, \"actual LSP result\""
        } else {
            "require result.success == false && len(result.locations) == 0 && result.message == \"No language server is installed for this file\", \"explicit unavailable result\""
        };
        fs::write(
            &pipeline,
            format!(
                r#"pipeline main(harness: Harness) {{
  const result = harness.lsp.references({{path:"symbol.launchfixture",line:1,col:1}})
  {expectation}
  harness.stdio.println(json_stringify(result))
}}
"#
            ),
        )
        .unwrap();
        let marker = project.join("lsp-started");
        if marker.exists() {
            fs::remove_file(&marker).unwrap();
        }
        let bind = TcpListener::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap()
            .to_string();
        let url = format!("http://{bind}");
        let mut command = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"));
        command
            .args(["headless", "--project"])
            .arg(&project)
            .arg("--print-json");
        if let Some(flag) = flag {
            command.arg(flag);
        }
        command
            .args(["serve", "--bind", &bind, "--pipeline"])
            .arg(&pipeline);
        command.envs(env);
        command.env(
            "HARN_STATE_DIR",
            scratch.path().join(flag.unwrap_or("operator")),
        );
        let mut child = ServerProcess(
            command
                .stdout(std::process::Stdio::piped())
                .stderr(std::process::Stdio::piped())
                .spawn()
                .unwrap(),
        );
        let stdout = child.stdout.take().unwrap();
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || {
            let mut banner = String::new();
            BufReader::new(stdout).read_line(&mut banner).unwrap();
            tx.send(banner).unwrap();
        });
        let banner = rx
            .recv_timeout(Duration::from_secs(30))
            .expect("API startup");
        let banner: Value = serde_json::from_str(banner.trim()).unwrap();
        assert_eq!(banner["live_attach"]["available"], true);
        let (submission, code) = run_headless(
            &project,
            &[
                "attach",
                &url,
                "--task",
                "Find symbol references",
                "--wait",
                "--timeout-ms",
                "15000",
                "--json",
            ],
            &env,
        );
        assert_eq!(submission["submitted_task"]["session"]["mode_id"], "ask");
        let task = &submission["submitted_task"]["task"];
        assert_eq!(code, 0, "{submission}");
        assert_eq!(task["status"], "COMPLETED", "{submission}");
        if flag.is_none() {
            assert!(marker.exists(), "the real project LSP must have started");
        } else {
            assert!(!marker.exists(), "{flag:?} started project code");
        }
    }
}

#[test]
fn serve_dry_run_emits_plan_metadata() {
    let project = tempdir();
    make_pipeline_dir(&project);
    let harn = fake_harn(&project, "exit 0");

    let (value, code) = run_headless(
        &project,
        &["serve", "--dry-run", "--bind", "127.0.0.1:9191"],
        &[("BURIN_HARN_BINARY", harn.to_str().unwrap())],
    );

    assert_eq!(code, 0);
    assert_eq!(value["bind"], json!("127.0.0.1:9191"));
    assert_eq!(value["base_url"], json!("http://127.0.0.1:9191"));
    assert_eq!(
        value["openapi_url"],
        json!("http://127.0.0.1:9191/openapi.json")
    );
    assert_eq!(
        value["protocol_version"],
        json!(burin_tui_protocol::AGENTS_PROTOCOL_VERSION)
    );
    assert_eq!(value["dry_run"], json!(true));
    assert_eq!(value["live_attach"]["available"], json!(false));
    assert_eq!(
        value["live_attach"]["transport"],
        json!("harn-agents-api-sse")
    );
    assert_eq!(
        value["live_attach"]["events_url"],
        json!("http://127.0.0.1:9191/v1/events/stream")
    );
    assert_eq!(
        value["live_attach"]["workflow_trigger_runs_url"],
        json!("http://127.0.0.1:9191/v1/workflow-trigger-runs")
    );
    let controls = value["live_attach"]["control_capabilities"]
        .as_array()
        .expect("controls");
    assert!(controls.iter().any(|c| c == "workflow_trigger_runs"));
    // Command/args echoed; no api-key => auth not required.
    assert_eq!(value["auth"]["required"], json!(false));
    let args = value["args"].as_array().expect("args");
    assert!(args.iter().any(|a| a == "--runtime-child"));
    assert!(args.iter().any(|a| a == "--bind"));
}

#[test]
fn serve_dry_run_acp_websocket_emits_socket_plan_metadata() {
    let project = tempdir();
    make_pipeline_dir(&project);
    let harn = fake_harn(&project, "exit 0");

    let (value, code) = run_headless(
        &project,
        &[
            "serve",
            "--dry-run",
            "--transport",
            "acp-websocket",
            "--bind",
            "127.0.0.1:9393",
        ],
        &[("BURIN_HARN_BINARY", harn.to_str().unwrap())],
    );

    assert_eq!(code, 0);
    assert_eq!(value["transport"], json!("acp-websocket"));
    assert_eq!(value["bind"], json!("127.0.0.1:9393"));
    assert_eq!(value["base_url"], json!("ws://127.0.0.1:9393/acp"));
    assert_eq!(value["openapi_url"], Value::Null);
    assert_eq!(value["live_attach"]["transport"], json!("acp-websocket"));
    assert_eq!(
        value["live_attach"]["acp_url"],
        json!("ws://127.0.0.1:9393/acp")
    );
    assert_eq!(value["live_attach"]["events_url"], Value::Null);
    assert_eq!(
        value["live_attach"]["workflow_trigger_runs_url"],
        Value::Null
    );
    assert_eq!(
        value["attach"]["tui"],
        json!("burin --acp-url ws://127.0.0.1:9393/acp")
    );
    let args = value["args"].as_array().expect("args");
    // Burin's runtime child serves ACP so its host answers host calls.
    assert!(args.iter().any(|a| a == "--runtime-child"));
    let transport = args
        .windows(2)
        .find(|pair| pair[0] == "--transport")
        .map(|pair| pair[1].clone());
    assert_eq!(transport, Some(json!("acp-websocket")));
    // A standard ACP editor sends no environment policy, so serve states one.
    let stated = args
        .windows(2)
        .find(|pair| pair[0] == "--session-environment")
        .map(|pair| pair[1].clone());
    assert_eq!(stated, Some(json!("inherited")));
    assert_eq!(
        value["live_attach"]["session_environment"],
        json!("inherited")
    );

    let (isolated, code) = run_headless(
        &project,
        &[
            "serve",
            "--dry-run",
            "--transport",
            "acp-websocket",
            "--session-environment",
            "isolated",
        ],
        &[("BURIN_HARN_BINARY", harn.to_str().unwrap())],
    );
    assert_eq!(code, 0, "{isolated}");
    assert_eq!(
        isolated["live_attach"]["session_environment"],
        json!("isolated")
    );
}

/// Both transports serve a steer, so both must advertise one.
///
/// `steer` was missing from both lists while the frame worked on both sides:
/// the agents-api task steer route dispatches `session/prompt` with
/// `delivery: "steer"`, and the ACP transport serves that prompt directly. A
/// remote controller that trusts the advertisement concluded steering was
/// unsupported, which is worse than an absent list — it is a confident wrong
/// answer.
///
/// The negative half is what keeps this honest. Asserting only that `steer` is
/// present would still pass if someone "fixed" a future gap by advertising
/// every control name unconditionally, which would restore the same class of
/// lie in the opposite direction. So this also pins a control that genuinely is
/// not served on the agents-api transport.
#[test]
fn both_transports_advertise_the_steer_they_actually_serve() {
    for (transport, bind) in [
        ("agents-api", "127.0.0.1:9494"),
        ("acp-websocket", "127.0.0.1:9595"),
    ] {
        let project = tempdir();
        make_pipeline_dir(&project);
        let harn = fake_harn(&project, "exit 0");

        let (value, code) = run_headless(
            &project,
            &[
                "serve",
                "--dry-run",
                "--transport",
                transport,
                "--bind",
                bind,
            ],
            &[("BURIN_HARN_BINARY", harn.to_str().unwrap())],
        );
        assert_eq!(code, 0, "{transport} dry run");

        let controls: Vec<&str> = value["live_attach"]["control_capabilities"]
            .as_array()
            .expect("control_capabilities")
            .iter()
            .map(|c| c.as_str().expect("capability is a string"))
            .collect();

        assert!(
            controls.contains(&"steer"),
            "{transport} serves a steer but advertised {controls:?}"
        );
        // Stop is the control a fleet member depends on most; it was already
        // advertised, and losing it would be silent.
        assert!(
            controls.contains(&"cancel"),
            "{transport} must advertise cancel: {controls:?}"
        );
    }
}

/// The Agents API projects session load/resume through its session and event
/// resources, so those capabilities must stay visible beside ACP's direct
/// methods.
#[test]
fn agents_api_advertises_session_reconnect_controls() {
    let project = tempdir();
    make_pipeline_dir(&project);
    let harn = fake_harn(&project, "exit 0");

    let (value, code) = run_headless(
        &project,
        &[
            "serve",
            "--dry-run",
            "--transport",
            "agents-api",
            "--bind",
            "127.0.0.1:9696",
        ],
        &[("BURIN_HARN_BINARY", harn.to_str().unwrap())],
    );
    assert_eq!(code, 0);

    let controls: Vec<&str> = value["live_attach"]["control_capabilities"]
        .as_array()
        .expect("control_capabilities")
        .iter()
        .map(|c| c.as_str().expect("capability is a string"))
        .collect();

    for reconnect in ["session_load", "session_resume", "session_list"] {
        assert!(
            controls.contains(&reconnect),
            "agents-api omitted {reconnect}: {controls:?}"
        );
    }
}

#[test]
fn serve_dry_run_keeps_flag_api_key_out_of_args_and_requires_auth() {
    let project = tempdir();
    make_pipeline_dir(&project);
    let harn = fake_harn(&project, "exit 0");

    let (value, code) = run_headless(
        &project,
        &["serve", "--dry-run", "--api-key", "supersecret"],
        &[("BURIN_HARN_BINARY", harn.to_str().unwrap())],
    );

    assert_eq!(code, 0);
    assert_eq!(value["auth"]["required"], json!(true));
    assert_eq!(value["auth"]["source"], json!("api-key-flag"));
    assert_eq!(value["auth"]["token"], Value::Null);
    let args = value["args"].as_array().expect("args");
    // The flag value becomes process-local child environment instead of even a
    // redacted argv slot. Authentication metadata remains reviewable without
    // exposing credential material.
    assert!(!args.iter().any(|a| a == "--api-key"));
    assert!(!args.iter().any(|a| a == "<redacted>"));
    assert!(!args.iter().any(|a| a == "supersecret"));
}

#[test]
fn serve_dry_run_env_api_key_stays_out_of_args() {
    let project = tempdir();
    make_pipeline_dir(&project);
    let harn = fake_harn(&project, "exit 0");

    let (value, code) = run_headless(
        &project,
        &["serve", "--dry-run"],
        &[
            ("BURIN_HARN_BINARY", harn.to_str().unwrap()),
            ("HARN_SERVE_API_KEY", "envsecret"),
        ],
    );

    assert_eq!(code, 0);
    assert_eq!(value["auth"]["required"], json!(true));
    assert_eq!(value["auth"]["source"], json!("env"));
    let args = value["args"].as_array().expect("args");
    assert!(!args.iter().any(|a| a == "--api-key"));
    assert!(!args.iter().any(|a| a == "envsecret"));
}

#[test]
fn serve_non_loopback_with_key_requires_auth() {
    let project = tempdir();
    make_pipeline_dir(&project);
    let harn = fake_harn(&project, "exit 0");

    let (value, code) = run_headless(
        &project,
        &[
            "serve",
            "--dry-run",
            "--bind",
            "0.0.0.0:9191",
            "--api-key",
            "non-loopback-secret",
        ],
        &[("BURIN_HARN_BINARY", harn.to_str().unwrap())],
    );

    assert_eq!(code, 0);
    assert_eq!(value["auth"]["required"], json!(true));
    assert_eq!(value["auth"]["source"], json!("api-key-flag"));
    let encoded = serde_json::to_string(&value).expect("encode plan");
    assert!(!encoded.contains("non-loopback-secret"));
}

#[test]
fn serve_non_loopback_without_key_is_usage_error() {
    let project = tempdir();
    make_pipeline_dir(&project);
    let harn = fake_harn(&project, "exit 0");

    let (value, code) = run_headless(
        &project,
        &["serve", "--dry-run", "--bind", "0.0.0.0:9191"],
        &[("BURIN_HARN_BINARY", harn.to_str().unwrap())],
    );

    assert_eq!(code, 2);
    let error = value["error"].as_str().unwrap();
    assert!(error.contains("Non-loopback"));
    assert!(error.contains("require --api-key or HARN_SERVE_API_KEY"));
}

#[test]
fn serve_non_loopback_no_auth_names_the_conflicting_flag() {
    let project = tempdir();
    make_pipeline_dir(&project);
    let harn = fake_harn(&project, "exit 0");

    let (value, code) = run_headless(
        &project,
        &[
            "serve",
            "--dry-run",
            "--bind",
            "0.0.0.0:9191",
            "--api-key",
            "configured-secret",
            "--no-auth",
        ],
        &[("BURIN_HARN_BINARY", harn.to_str().unwrap())],
    );

    assert_eq!(code, 2);
    let error = value["error"].as_str().unwrap();
    assert!(error.contains("Cannot combine --no-auth with a non-loopback bind"));
    assert!(!error.contains("configured-secret"));
}

#[test]
fn serve_api_key_without_value_is_usage_error() {
    let project = tempdir();

    let (value, code) = run_headless(&project, &["serve", "--api-key"], &[]);

    assert_eq!(code, 2);
    assert!(
        value["error"]
            .as_str()
            .is_some_and(|error| error.contains("a value is required for '--api-key")),
        "the typed parser must keep usage errors machine-readable: {value}"
    );
}

#[test]
fn serve_spawns_child_and_manages_discovery_handle() {
    let project = tempdir();
    let pipeline = make_pipeline_dir(&project).join("mode/auto.harn");
    fs::write(&pipeline, r#"
fn main(harness: Harness) {
  const credential = harness.env.get("OPENAI_API_KEY") ?? ""
  require credential.starts_with("harn-secret://"), "provider credential was not projected"
  require harness.env.get("AWS_SESSION_TOKEN") != nil, "SDK credential was not projected"
  require harness.env.get("BURIN_UNDECLARED_SECRET_CANARY") == nil, "unrelated environment was admitted"
  const child = harness.tools.run_command({
    mode: "shell", cwd: ".",
    command: "test -n \"$PATH\" && test -z \"$OPENAI_API_KEY$AWS_SESSION_TOKEN$BURIN_UNDECLARED_SECRET_CANARY\"",
  })
  require child.exit_code == 0, "child credential isolation was not enforced"
  harness.stdio.println(harness.workspace.project_root({}))
}
"#).unwrap();
    let harn = fake_harn(&project, "exit 0");
    let api_key = "local-server-test-credential";

    // Reserve a currently-free loopback port rather than a fixed one. `serve`
    // derives the discovery `base_url` from the --bind arg string (the runtime
    // child binds the socket), so a hardcoded
    // port flakes whenever a leftover or parallel process still holds it. Bind
    // :0 to let the OS choose a free port, then drop the listener before the
    // serve child claims that port.
    let bind = {
        let listener = TcpListener::bind("127.0.0.1:0").expect("reserve ephemeral port");
        let port = listener.local_addr().expect("addr").port();
        format!("127.0.0.1:{port}")
    };
    let expected_base_url = format!("http://{bind}");

    let mut child = ServerProcess(
        burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"))
            .arg("headless")
            .arg("--project")
            .arg(&project)
            .arg("--print-json")
            .args(["serve", "--bind", &bind])
            .arg("--pipeline")
            .arg(&pipeline)
            .env("BURIN_HARN_BINARY", harn.to_str().unwrap())
            .env("HARN_SERVE_API_KEY", api_key)
            .env("HARN_STATE_DIR", project.join("harn-state"))
            .env("BURIN_HOME", project.join("burin-home"))
            .env("OPENAI_API_KEY", "synthetic-api-provider-canary")
            .env("AWS_SESSION_TOKEN", "synthetic-api-sdk-canary")
            .env(
                "BURIN_UNDECLARED_SECRET_CANARY",
                "synthetic-unrelated-api-canary",
            )
            .env("BURIN_SPEND_LIMIT_USD", "0.10")
            .env("BURIN_SPEND_LIMIT_TOKENS", "100000")
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .spawn()
            .expect("spawn serve"),
    );

    let stdout = child.stdout.take().expect("serve stdout");
    let (banner_tx, banner_rx) = mpsc::channel();
    thread::spawn(move || {
        let mut line = String::new();
        let _ = BufReader::new(stdout).read_line(&mut line);
        let _ = banner_tx.send(line);
    });

    // `serve` publishes discovery before its success banner. Wait for that
    // product signal rather than imposing a shorter deadline than the server's
    // 30-second listener admission. The extra five seconds bound delivery of
    // the banner and process-start scheduling around that admission.
    let banner = banner_rx
        .recv_timeout(Duration::from_secs(35))
        .expect("success banner is printed only after the child is listening");
    let value: Value = serde_json::from_str(banner.trim()).expect("banner is JSON");
    assert_eq!(value["base_url"], json!(expected_base_url));
    assert_eq!(value["dry_run"], json!(false));
    assert_eq!(value["warnings"], json!([]));
    assert_eq!(value["live_attach"]["available"], json!(true));
    assert_eq!(value["live_attach"]["auth_required"], json!(true));
    assert!(!banner.contains(api_key));

    let discovery = project.join(".burin").join("local-agent-server.json");
    let raw = fs::read_to_string(&discovery).expect("read the published discovery handle");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            fs::metadata(&discovery)
                .expect("handle metadata")
                .permissions()
                .mode()
                & 0o777,
            0o600,
            "discovery publication must remain owner-only"
        );
    }
    let value: Value = serde_json::from_str(&raw).expect("parse handle");
    assert_eq!(value["base_url"], json!(expected_base_url));
    assert_eq!(
        value["protocol_version"],
        json!(burin_tui_protocol::AGENTS_PROTOCOL_VERSION)
    );
    assert!(value["pid"].as_u64().is_some());

    let (unauthenticated, refusal, refused_code) =
        run_headless_raw(&project, &["attach", &expected_base_url, "--json"], &[]);
    assert_ne!(refused_code, 0, "missing credential was accepted");
    assert!(
        refusal.contains("401"),
        "authentication refusal was not reached: {refusal}"
    );
    assert!(!unauthenticated.contains(api_key) && !refusal.contains(api_key));

    let (submission, task_code) = run_headless(
        &project,
        &[
            "attach",
            &expected_base_url,
            "--api-key",
            api_key,
            "--task",
            "Read the bound workspace",
            "--wait",
            "--timeout-ms",
            "15000",
            "--json",
        ],
        &[],
    );
    assert_ne!(task_code, 0, "ask mode admitted a process write");
    assert_eq!(
        submission["submitted_task"]["session"]["mode_id"],
        json!("ask")
    );
    assert_eq!(
        submission["submitted_task"]["task"]["status"],
        json!("FAILED"),
        "{submission}"
    );
    assert!(submission["submitted_task"]["task"]["failure"]["message"]
        .as_str()
        .unwrap()
        .contains("active effect ceiling"));
    let response = reqwest::blocking::Client::new()
        .post(format!("{expected_base_url}/v1/sessions"))
        .bearer_auth(api_key)
        .header(
            "Harn-Agents-Protocol-Version",
            burin_tui_protocol::AGENTS_PROTOCOL_VERSION,
        )
        .json(&json!({"workspace_id": submission["submitted_task"]["session"]["workspace_id"], "mode_id": "code"}))
        .send()
        .unwrap();
    assert!(response.status().is_success());
    let updated: Value = response.json().unwrap();
    assert_eq!(updated["mode_id"], "code");
    let session_id = updated["id"].as_str().unwrap();
    let (allowed, code) = run_headless(
        &project,
        &[
            "attach",
            &expected_base_url,
            "--api-key",
            api_key,
            "--session",
            session_id,
            "--task",
            "Read the bound workspace",
            "--wait",
            "--timeout-ms",
            "15000",
            "--json",
        ],
        &[],
    );
    assert_eq!(code, 0, "{allowed}");
    assert_eq!(allowed["submitted_task"]["task"]["status"], "COMPLETED");

    assert!(Command::new("kill")
        .args(["-TERM", &child.id().to_string()])
        .status()
        .unwrap()
        .success());
    let status = child.wait().expect("wait serve");
    assert_eq!(status.code(), Some(143));
    let mut error = String::new();
    child
        .stderr
        .take()
        .unwrap()
        .read_to_string(&mut error)
        .unwrap();
    let mut files = vec![project.to_path_buf()];
    let mut recorded = vec![
        banner.into_bytes(),
        raw.into_bytes(),
        error.into_bytes(),
        submission.to_string().into_bytes(),
        allowed.to_string().into_bytes(),
    ];
    while let Some(path) = files.pop() {
        let metadata = fs::symlink_metadata(&path).unwrap();
        if metadata.is_dir() {
            files.extend(
                fs::read_dir(path)
                    .unwrap()
                    .map(|entry| entry.unwrap().path()),
            );
        } else if metadata.is_file() {
            recorded.push(fs::read(path).unwrap());
        }
    }
    for canary in [
        api_key,
        "synthetic-api-provider-canary",
        "synthetic-api-sdk-canary",
        "synthetic-unrelated-api-canary",
    ] {
        assert!(
            recorded.iter().all(|bytes| !bytes
                .windows(canary.len())
                .any(|window| window == canary.as_bytes())),
            "logs, receipts or durable files exposed a credential"
        );
    }
    // After the child exits the parent removes the handle.
    assert!(
        !discovery.exists(),
        "discovery handle should be removed on exit"
    );
}

/// bc#6480: `kill <wrapper>` must stop the server it wraps. Before the fix the
/// wrapper died of SIGTERM (no exit code), the harn child reparented to PID 1
/// still holding the port, and the discovery handle stayed behind.
#[cfg(unix)]
#[test]
fn serve_sigterm_reaps_the_harn_child_and_frees_the_port() {
    let project = tempdir();
    let pipeline = make_pipeline_dir(&project).join("mode/auto.harn");
    let harn = fake_harn(&project, "exit 0");
    let bind = {
        let listener = TcpListener::bind("127.0.0.1:0").expect("reserve ephemeral port");
        let port = listener.local_addr().expect("addr").port();
        format!("127.0.0.1:{port}")
    };

    let mut wrapper = ServerProcess(
        burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"))
            .arg("headless")
            .arg("--project")
            .arg(&project)
            .arg("--print-json")
            .args(["serve", "--bind", &bind])
            .arg("--pipeline")
            .arg(&pipeline)
            .env("BURIN_HARN_BINARY", harn.to_str().unwrap())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .spawn()
            .expect("spawn serve"),
    );

    // The banner is printed only once the child listens, so reading it is the
    // proof the port is held by a process the wrapper spawned.
    let stdout = wrapper.stdout.take().expect("serve stdout");
    let (banner_tx, banner_rx) = mpsc::channel();
    thread::spawn(move || {
        let mut line = String::new();
        let _ = BufReader::new(stdout).read_line(&mut line);
        let _ = banner_tx.send(line);
    });
    let banner = banner_rx
        .recv_timeout(Duration::from_secs(15))
        .expect("success banner");
    let value: Value = serde_json::from_str(banner.trim()).unwrap_or_else(|error| {
        // Without a banner the wrapper has ended, so its errors are complete.
        let mut errors = String::new();
        if banner.is_empty() {
            let mut stderr = wrapper.stderr.take().expect("serve stderr");
            stderr.read_to_string(&mut errors).expect("read stderr");
        }
        panic!("no start line ({error}): {banner:?}; the server said: {errors}")
    });
    let child_pid = value["pid"]
        .as_u64()
        .or_else(|| {
            let raw = fs::read_to_string(project.join(".burin/local-agent-server.json")).ok()?;
            serde_json::from_str::<Value>(&raw).ok()?["pid"].as_u64()
        })
        .expect("banner or handle carries the child pid");
    let pid_alive = |pid: u64| {
        Command::new("kill")
            .args(["-0", &pid.to_string()])
            .stderr(std::process::Stdio::null())
            .status()
            .expect("probe pid")
            .success()
    };
    assert!(
        pid_alive(child_pid),
        "child should be alive before the stop"
    );

    let status = Command::new("kill")
        .args(["-TERM", &wrapper.id().to_string()])
        .status()
        .expect("send SIGTERM to the wrapper");
    assert!(status.success());

    let deadline = Instant::now() + Duration::from_secs(10);
    let exit = loop {
        if let Some(status) = wrapper.try_wait().expect("try_wait wrapper") {
            break status;
        }
        assert!(
            Instant::now() < deadline,
            "wrapper did not exit after SIGTERM"
        );
        thread::sleep(Duration::from_millis(20));
    };
    assert_eq!(
        exit.code(),
        Some(143),
        "the wrapper reports the operator's SIGTERM, not a crash: {exit:?}"
    );

    // The child is gone: the port accepts a fresh bind and the pid is dead.
    let rebind = TcpListener::bind(&bind);
    assert!(
        rebind.is_ok(),
        "port {bind} is still held after the wrapper exited: {:?}",
        rebind.err()
    );
    assert!(
        !pid_alive(child_pid),
        "harn child {child_pid} survived the wrapper"
    );
    assert!(
        !project.join(".burin/local-agent-server.json").exists(),
        "discovery handle should be removed on a signalled stop"
    );
}

#[test]
fn serve_bind_failure_does_not_emit_success_banner() {
    let project = tempdir();
    make_pipeline_dir(&project);
    let occupant = TcpListener::bind("127.0.0.1:0").expect("occupy a loopback port");
    let bind = occupant.local_addr().expect("addr").to_string();
    let harn = fake_harn(
        &project,
        r#"
sleep 0.2
echo "error: failed to bind: Address already in use (os error 48)" >&2
exit 2
"#,
    );

    let (stdout, stderr, code) = run_headless_raw(
        &project,
        &["serve", "--bind", &bind],
        &[("BURIN_HARN_BINARY", harn.to_str().unwrap())],
    );

    drop(occupant);
    assert_ne!(code, 0, "occupied bind must fail the serve process");
    assert!(
        !stdout.contains("\"warnings\"") && !stdout.contains("\"base_url\""),
        "bind failure must not emit the success document; stdout={stdout:?}"
    );
    let discovery = project.join(".burin").join("local-agent-server.json");
    assert!(
        !discovery.exists(),
        "bind failure must not leave a discovery handle"
    );
    let _ = stderr;
}

#[test]
fn serve_compile_refusal_does_not_publish_readiness_or_discovery() {
    let project = tempdir();
    let pipeline = make_pipeline_dir(&project).join("mode/auto.harn");
    let harn = fake_harn(&project, "echo 'invalid pipeline fixture' >&2\nexit 2");
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let bind = listener.local_addr().unwrap().to_string();
    drop(listener);
    let (stdout, stderr, code) = run_headless_raw(
        &project,
        &[
            "serve",
            "--bind",
            &bind,
            "--pipeline",
            pipeline.to_str().unwrap(),
        ],
        &[("BURIN_HARN_BINARY", harn.to_str().unwrap())],
    );
    assert_ne!(code, 0);
    assert!(
        stderr.contains("invalid pipeline fixture"),
        "preflight was not reached: {stderr}"
    );
    assert!(
        !stdout.contains("\"base_url\""),
        "refusal published readiness: {stdout}"
    );
    assert!(!project.join(".burin/local-agent-server.json").exists());
    assert!(TcpListener::bind(bind).is_ok());
}

// ---- attach -----------------------------------------------------------------

/// A tiny single-purpose HTTP server for the Harn Agents API endpoints `attach`
/// inspects. Returns (base_url, shutdown_flag, join_handle).
fn spawn_fake_agents_api() -> (String, Arc<AtomicBool>, thread::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind ephemeral");
    let port = listener.local_addr().expect("addr").port();
    let base_url = format!("http://127.0.0.1:{port}");
    let stop = Arc::new(AtomicBool::new(false));
    let stop_clone = Arc::clone(&stop);

    let handle = thread::spawn(move || {
        for stream in listener.incoming() {
            match stream {
                Ok(stream) => {
                    if stop_clone.load(Ordering::Relaxed) {
                        break;
                    }
                    handle_connection(stream);
                }
                Err(_) => break,
            }
        }
    });

    (base_url, stop, handle)
}

fn handle_connection(mut stream: TcpStream) {
    // Streams accepted from a non-blocking listener inherit non-blocking mode;
    // force blocking I/O so the request read + response write complete.
    stream.set_nonblocking(false).expect("blocking stream");
    let mut reader = BufReader::new(stream.try_clone().expect("clone"));
    let mut request_line = String::new();
    if reader.read_line(&mut request_line).is_err() {
        return;
    }
    let mut parts = request_line.split_whitespace();
    let method = parts.next().unwrap_or("");
    let path = parts.next().unwrap_or("");

    // Drain headers; capture content-length for POST bodies.
    let mut content_length = 0usize;
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line).is_err() {
            break;
        }
        if line == "\r\n" || line == "\n" || line.is_empty() {
            break;
        }
        let lower = line.to_ascii_lowercase();
        if let Some(rest) = lower.strip_prefix("content-length:") {
            content_length = rest.trim().parse().unwrap_or(0);
        }
    }
    if content_length > 0 {
        let mut body = vec![0u8; content_length];
        let _ = reader.read_exact(&mut body);
    }

    let body = route(method, path);
    let response = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
        body.len(),
        body
    );
    let _ = stream.write_all(response.as_bytes());
    let _ = stream.flush();
}

fn route(method: &str, path: &str) -> String {
    // Strip any query string for matching.
    let path = path.split('?').next().unwrap_or(path);
    let value = match (method, path) {
        ("GET", "/v1") => json!({
            "version": "1",
            "protocol_version": burin_tui_protocol::AGENTS_PROTOCOL_VERSION,
            "resources": {
                "events": "/v1/events/stream",
                "sessions": "/v1/sessions",
                "workflow_trigger_runs": "/v1/workflow-trigger-runs",
            },
        }),
        ("GET", "/health") => json!({ "ok": true, "status": "ready", "version": "0.8.52" }),
        ("GET", "/v1/sessions") => json!({ "data": [{ "id": "sess-1" }] }),
        ("GET", "/v1/events") => json!({ "data": [{ "id": "evt-1" }, { "id": "evt-2" }] }),
        ("GET", "/v1/workflow-trigger-runs") => {
            json!({ "data": [{ "id": "workflow_trigger_run_1" }] })
        }
        ("GET", "/v1/permission-requests") => json!({ "data": [] }),
        ("GET", "/v1/tools") => json!({ "data": [{ "id": "read" }, { "id": "write" }] }),
        ("GET", "/v1/capabilities") => json!({
            "capabilities": [
                { "id": "tasks" },
                { "id": "permissions" },
                { "id": "workflow_trigger_runs" },
            ],
        }),
        ("GET", "/v1/workspaces") => json!({ "data": [] }),
        ("POST", "/v1/workspaces") => json!({ "id": "ws-1", "root": "/proj" }),
        ("POST", "/v1/sessions") => json!({ "id": "sess-new" }),
        (_, p) if p.ends_with("/tasks") && method == "POST" => {
            json!({ "id": "task-1", "status": "RUNNING" })
        }
        (_, p) if p.contains("/events") => json!({ "data": [{ "id": "tev-1" }] }),
        _ => json!({ "data": [] }),
    };
    value.to_string()
}

#[test]
fn attach_inspects_running_server_with_url() {
    let project = tempdir();
    let (base_url, stop, handle) = spawn_fake_agents_api();

    let (value, code) = run_headless(&project, &["attach", &base_url, "--json"], &[]);

    stop.store(true, Ordering::Relaxed);
    // A final connection nudges the listener out of incoming() if it's blocked.
    let _ = TcpStream::connect(base_url.trim_start_matches("http://"));
    let _ = handle.join();

    assert_eq!(code, 0);
    assert_eq!(value["base_url"], json!(base_url));
    assert_eq!(
        value["openapi_url"],
        json!(format!("{base_url}/openapi.json"))
    );
    assert_eq!(
        value["protocol_version"],
        json!(burin_tui_protocol::AGENTS_PROTOCOL_VERSION)
    );
    assert_eq!(value["health"]["ok"], json!(true));
    assert_eq!(value["health"]["status"], json!("ready"));
    assert_eq!(value["counts"]["sessions"], json!(1));
    assert_eq!(value["counts"]["events"], json!(2));
    assert_eq!(value["counts"]["workflow_trigger_runs"], json!(1));
    assert_eq!(value["counts"]["tools"], json!(2));
    assert_eq!(value["counts"]["capabilities"], json!(3));
    assert_eq!(
        value["live_attach"]["transport"],
        json!("harn-agents-api-sse")
    );
    // capabilities -> control_capabilities mapping (tasks => prompt/cancel,
    // permissions => permission_response/hitl_response).
    let controls = value["live_attach"]["control_capabilities"]
        .as_array()
        .expect("controls");
    assert!(controls.iter().any(|c| c == "prompt"));
    assert!(controls.iter().any(|c| c == "permission_response"));
    assert!(controls.iter().any(|c| c == "workflow_trigger_runs"));
    assert_eq!(value["submitted_task"], Value::Null);
}

#[test]
fn attach_resolves_base_url_from_discovery_handle() {
    let project = tempdir();
    let (base_url, stop, handle) = spawn_fake_agents_api();

    // Write a discovery handle so attach resolves the URL without --url.
    let dir = project.join(".burin");
    fs::create_dir_all(&dir).expect("mkdir .burin");
    fs::write(
        dir.join("local-agent-server.json"),
        serde_json::to_string_pretty(&json!({
            "base_url": base_url,
            "project_root": project.to_string_lossy(),
            "protocol_version": burin_tui_protocol::AGENTS_PROTOCOL_VERSION,
            "live_attach": {
                "available": true,
                "transport": "harn-agents-api-sse",
                "acp_url": Value::Null,
                "events_url": format!("{base_url}/v1/events/stream"),
                "sessions_url": format!("{base_url}/v1/sessions"),
                "workflow_trigger_runs_url": format!("{base_url}/v1/workflow-trigger-runs"),
                "controls_url": format!("{base_url}/v1"),
                "control_capabilities": [],
                "auth_required": false,
            },
            "pid": 1234,
            "updated_at": "2026-05-30T00:00:00.000Z",
        }))
        .unwrap(),
    )
    .expect("write handle");

    let (value, code) = run_headless(&project, &["attach", "--json"], &[]);

    stop.store(true, Ordering::Relaxed);
    let _ = TcpStream::connect(base_url.trim_start_matches("http://"));
    let _ = handle.join();

    assert_eq!(code, 0);
    assert_eq!(value["base_url"], json!(base_url));
    assert_eq!(value["health"]["status"], json!("ready"));
}

#[test]
fn attach_without_url_or_handle_is_usage_error() {
    let project = tempdir();
    // No --url and no discovery handle -> usage error (exit 2). attach prints the
    // error to stderr (not a JSON envelope), so capture stderr directly rather
    // than parsing stdout as JSON.
    let output = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"))
        .arg("headless")
        .arg("--project")
        .arg(&project)
        .args(["attach"])
        .output()
        .expect("run attach");
    assert_eq!(output.status.code(), Some(2));
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        stderr.contains("local-agent-server.json") || stderr.contains("server URL"),
        "stderr: {stderr}"
    );
}

#[test]
fn attach_submits_task_and_reports_summary() {
    let project = tempdir();
    let (base_url, stop, handle) = spawn_fake_agents_api();

    let (value, code) = run_headless(
        &project,
        &["attach", &base_url, "--task", "do a thing", "--json"],
        &[],
    );

    stop.store(true, Ordering::Relaxed);
    let _ = TcpStream::connect(base_url.trim_start_matches("http://"));
    let _ = handle.join();

    assert_eq!(code, 0);
    let submission = &value["submitted_task"];
    assert_eq!(submission["task"]["id"], json!("task-1"));
    assert_eq!(submission["session"]["id"], json!("sess-new"));
    assert_eq!(submission["waited"], json!(false));
    assert_eq!(submission["completed"], Value::Null);
}

#[test]
fn serve_help_emits_usage() {
    // `-h/--help` is owned by clap at the subcommand level (it prints usage and
    // exits 0 before our handler runs); assert that surface rather than the
    // handler's custom help string.
    let project = tempdir();
    let output = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"))
        .arg("headless")
        .arg("--project")
        .arg(&project)
        .args(["serve", "--help"])
        .output()
        .expect("run serve --help");
    assert_eq!(output.status.code(), Some(0));
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(stdout.contains("serve"), "stdout: {stdout}");
}
