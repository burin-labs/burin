//! A headless run with a control socket forwards an approval ask to its
//! controller instead of refusing it.
//!
//! The fixture runs one command under `--approve auto`, with a workspace rule
//! that sends `run` to `ask`. `auto` is needed so the run envelope itself is
//! authorized; `auto-edit` refuses the whole run before any tool is reached,
//! which would make every assertion here pass without an ask ever being
//! raised. The command writes [`ASK_EFFECT_FILE`], so the
//! file on disk is the observable for "the call ran", which no receipt of ours
//! can establish. The three tests are the three answers a controller can give:
//! allow (the file exists), silence (refused at the timeout, no file), and no
//! controller at all (the pre-existing refusal, no file).

use super::*;

pub(super) const ASK_EFFECT_FILE: &str = "ask_effect.txt";
pub(super) const ASK_TASK: &str = "Run the fixture command once.";

pub(super) fn write_ask_mock(dir: &Path) -> PathBuf {
    std::fs::create_dir_all(dir.join(".burin")).expect("create workspace policy dir");
    std::fs::write(
        dir.join(".burin").join("permission-policy.json"),
        json!({"rules": [{"id": "ask-before-run", "action": "ask", "match": {"tool": "run"}}]})
            .to_string(),
    )
    .expect("write workspace ask rule");
    std::fs::write(
        dir.join("ask_effect.py"),
        format!("from pathlib import Path\nPath('{ASK_EFFECT_FILE}').write_text('ran')\n"),
    )
    .expect("write ask effect fixture");
    write_mock(
        dir,
        "llm-mock-forwarded-ask.jsonl",
        &with_completion_judge(
            [
                llm_mock_auxiliary_absorber(),
                json!({
                    "id": "ask-run",
                    "scope": "agent.main",
                    "consume": "once",
                    "match": "*",
                    "tool_calls": [{
                        "name": "run",
                        "arguments": { "command": "python3 ask_effect.py" }
                    }]
                }),
                done_row("done"),
            ],
            "The fixture command was handled.",
        ),
    )
}

/// Spawn the real binary under `auto`. `socket` is `None` for the
/// negative control, which must take the path it took before forwarding.
fn spawn_ask_run(
    project: &Path,
    socket: Option<&Path>,
    ask_timeout: Option<&str>,
    supervised: bool,
) -> Spawned {
    spawn_ask_run_with_verifier(project, socket, ask_timeout, supervised, None, None)
}

fn spawn_ask_run_with_verifier(
    project: &Path,
    socket: Option<&Path>,
    ask_timeout: Option<&str>,
    supervised: bool,
    verify_command: Option<&str>,
    trust_ledger: Option<&Path>,
) -> Spawned {
    let mock_path = if verify_command.is_some() {
        std::fs::create_dir_all(project.join(".burin")).expect("workspace policy directory");
        std::fs::write(
            project.join(".burin/permission-policy.json"),
            json!({"rules": [{"id": "ask-before-verifier", "action": "ask", "match": {"tool": "verify"}}]}).to_string(),
        ).expect("workspace verifier ask rule");
        write_mock(
            project,
            "llm-mock-verifier-ask.jsonl",
            &with_completion_judge(
                [
                    llm_mock_auxiliary_absorber(),
                    json!({"id": "verify", "scope": "agent.main", "consume": "once", "match": "*", "tool_calls": [{"name": "verify", "arguments": {}}]}),
                    done_row("done"),
                ],
                "The verifier result is recorded.",
            ),
        )
    } else {
        write_ask_mock(project)
    };
    spawn_mocked_run(
        project,
        &mock_path,
        socket,
        ask_timeout,
        supervised,
        verify_command,
        trust_ledger,
    )
}

/// Spawn the real binary on a scripted model. The run keeps its event log in
/// the project's `events` folder.
pub(super) fn spawn_mocked_run(
    project: &Path,
    mock_path: &Path,
    socket: Option<&Path>,
    ask_timeout: Option<&str>,
    supervised: bool,
    verify_command: Option<&str>,
    trust_ledger: Option<&Path>,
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
            "--no-web",
            "--timeout",
            AGENT_TEST_TIMEOUT_SECONDS,
            "--inactivity-timeout",
            AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
        ])
        .arg("--llm-mock")
        .arg(mock_path)
        .arg("--task")
        .arg(ASK_TASK)
        .env("BURIN_PIPELINE_DIR", bundled_pipelines_dir())
        .env("BURIN_SKIP_KEYCHAIN", "1")
        .env("BURIN_PROVIDER_CATALOG", &catalog)
        .env("HARN_EVENT_LOG_BACKEND", "file")
        .env("HARN_EVENT_LOG_DIR", project.join("events"))
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    // With a ledger of its own the run depends on what that file says.
    match trust_ledger {
        Some(ledger) => command.env("BURIN_WORKSPACE_TRUST_PATH", ledger),
        None => command.arg("--trust-workspace"),
    };
    if let Some(verifier) = verify_command {
        command.arg("--verify-command").arg(verifier);
    }
    if let Some(socket) = socket {
        command.arg("--control-socket").arg(socket);
    }
    if let Some(seconds) = ask_timeout {
        command.args(["--ask-timeout", seconds]);
    }
    if supervised {
        // The test holds the write end, as a worker pool does.
        command.arg("--exit-with-controller").stdin(Stdio::piped());
    }
    with_hermetic_burin_home(&mut command, project);
    with_hermetic_harn_roots(&mut command, project);
    lane.apply_isolation(&mut command);
    Spawned {
        child: command.spawn().expect("spawn burin headless agent"),
        _lane: lane,
    }
}

#[test]
fn a_refused_prepared_verifier_is_named_in_the_persisted_events() {
    const VERIFIER: &str = "printf prepared-verifier-refusal > refusal-marker";
    for allow in [true, false] {
        let project = socket_project_dir();
        let project = project.path();
        let socket_home = socket_home();
        let socket = socket_path(&socket_home);
        let mut spawned =
            spawn_ask_run_with_verifier(project, Some(&socket), None, false, Some(VERIFIER), None);
        let ask = wait_for_pending_ask(&socket, &mut spawned.child);
        assert_eq!(ask["tool"], "verify", "{ask}");
        assert_eq!(
            ask["input"]["command"], VERIFIER,
            "the host receives the prepared verifier, not empty model arguments: {ask}"
        );
        assert!(
            !project.join("refusal-marker").exists(),
            "the verifier cannot run before the controller answers"
        );
        let receipt = answer(
            &socket,
            json!({
                "jsonrpc": "2.0", "id": ask["requestId"],
                "result": {"outcome": if allow { "allow" } else { "deny" }, "reason": "fixture controller decision"},
            }),
        );
        assert_eq!(
            receipt["result"]["decision"],
            if allow { "allow_once" } else { "deny" },
            "{receipt}"
        );
        let run = finish(spawned);
        assert_eq!(run.status.success(), allow, "{}", run.stdout);
        assert_eq!(
            project.join("refusal-marker").exists(),
            allow,
            "{}",
            run.stdout
        );
        assert_eq!(
            run.value["authority_receipt"]["executor_invoked"], true,
            "the prepared run must reach its VM: {}",
            run.stdout
        );

        let updates = persisted_tool_updates(&project.join("events"));
        let denials: Vec<_> = updates
            .iter()
            .map(|update| &update["raw_output"]["denial"])
            .filter(|denial| denial.is_object())
            .collect();
        if allow {
            assert!(denials.is_empty(), "{denials:?}");
            assert!(updates.iter().any(|update| update["status"] == "completed"));
        } else {
            assert_eq!(denials.len(), 1, "{denials:?}");
            assert_eq!(denials[0]["gate"], "host_rejected");
            assert_eq!(denials[0]["denied_commands"], json!([VERIFIER]));
            assert_eq!(updates.last().expect("updates")["status"], "failed");
        }
    }
}

/// Every tool call update of a run, in the order its event log kept them.
pub(super) fn persisted_tool_updates(dir: &Path) -> Vec<Value> {
    let logs = std::fs::read_dir(dir).expect("the run's event log");
    let mut updates = Vec::new();
    for path in logs.map(|entry| entry.expect("event log entry").path()) {
        if path
            .extension()
            .is_some_and(|extension| extension == "jsonl")
        {
            let text = std::fs::read_to_string(&path).expect("read the event log");
            let events = text
                .lines()
                .map(|line| serde_json::from_str::<Value>(line).expect("event"));
            updates.extend(events.filter(|event| event["type"] == "tool_call_update"));
        }
    }
    updates
}

/// Block until the run lists a waiting ask, and return it.
pub(super) fn wait_for_pending_ask(socket: &Path, child: &mut Child) -> Value {
    let deadline = Instant::now() + READY_TIMEOUT;
    let mut last = Value::Null;
    while Instant::now() < deadline {
        if let Ok(Some(status)) = child.try_wait() {
            panic!(
                "the run exited ({status}) before it forwarded an ask; last status: {last}; \
                 child stderr: {}; child stdout: {}",
                drain(child.stderr.take()),
                drain(child.stdout.take()),
            );
        }
        if socket.exists() && UnixStream::connect(socket).is_ok() {
            if let Some(result) = call(socket, "session/list", json!({})).get("result") {
                last = result.clone();
                if let Some(ask) = result["pendingAsks"]
                    .as_array()
                    .and_then(|asks| asks.first())
                {
                    return ask.clone();
                }
            }
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    let _ = child.kill();
    panic!(
        "the run never listed a pending ask; last status: {last}; socket exists: {}; \
         child stderr: {}",
        socket.exists(),
        drain(child.stderr.take())
    );
}

/// Send a JSON-RPC response frame, the controller's answer to an ask.
pub(super) fn answer(socket: &Path, frame: Value) -> Value {
    let mut stream = UnixStream::connect(socket).expect("connect control socket");
    stream
        .set_read_timeout(Some(Duration::from_secs(30)))
        .expect("read timeout");
    stream
        .write_all(format!("{frame}\n").as_bytes())
        .expect("write answer");
    let mut line = String::new();
    BufReader::new(&stream)
        .read_line(&mut line)
        .expect("read answer receipt");
    serde_json::from_str(line.trim()).expect("decode answer receipt")
}

#[test]
fn an_allowed_ask_runs_exactly_that_call() {
    let project = socket_project_dir();
    let project = project.path();
    let socket_home = socket_home();
    let socket = socket_path(&socket_home);
    let mut spawned = spawn_ask_run(project, Some(&socket), None, false);

    let ask = wait_for_pending_ask(&socket, &mut spawned.child);
    assert!(
        ask["input"].to_string().contains("ask_effect.py"),
        "the controller is shown the call it decides: {ask}"
    );
    assert!(
        !project.join(ASK_EFFECT_FILE).exists(),
        "the call must not run before it is answered"
    );
    let request_id = ask["requestId"].as_str().expect("ask request id");
    let receipt = answer(
        &socket,
        json!({"jsonrpc": "2.0", "id": request_id, "result": {"outcome": "allow"}}),
    );
    assert_eq!(
        receipt["result"]["decision"],
        json!("allow_once"),
        "{receipt}"
    );

    let run = finish(spawned);
    assert_eq!(
        std::fs::read_to_string(project.join(ASK_EFFECT_FILE))
            .ok()
            .as_deref(),
        Some("ran"),
        "the allowed call must run: {}",
        run.stdout
    );
    let calls = run.value["tool_call_events"]
        .as_array()
        .expect("tool call events");
    assert!(
        calls.iter().any(
            |event| event["tool_name"] == json!("run") && event["status"] == json!("completed")
        ),
        "the run call completed: {}",
        run.stdout
    );
}

#[test]
fn an_unanswered_ask_is_refused_at_its_timeout() {
    let project = socket_project_dir();
    let project = project.path();
    let socket_home = socket_home();
    let socket = socket_path(&socket_home);
    let mut spawned = spawn_ask_run(project, Some(&socket), Some("2"), false);

    // Proves the ask was forwarded, so the refusal below is the timeout and
    // not a fixture that never asked.
    wait_for_pending_ask(&socket, &mut spawned.child);

    let run = finish(spawned);
    assert_run_refused_by_host(project, &run);
}

#[test]
fn a_stop_refuses_a_waiting_ask_without_waiting_for_its_timeout() {
    let project = socket_project_dir();
    let project = project.path();
    let socket_home = socket_home();
    let socket = socket_path(&socket_home);
    // With no `--ask-timeout` the ask waits on the default, so an expiry would
    // end the run as a host refusal or a run timeout. `user_cancelled` below
    // is the typed decision that the stop, not a clock, refused the ask.
    let mut spawned = spawn_ask_run(project, Some(&socket), None, false);
    wait_for_pending_ask(&socket, &mut spawned.child);

    let session_id = call(&socket, "session/list", json!({}))["result"]["sessionId"]
        .as_str()
        .expect("a running run names its session")
        .to_string();
    let stop = call(
        &socket,
        "session/cancel",
        json!({ "sessionId": session_id }),
    );
    assert_eq!(stop["result"]["delivery"], json!("accepted"), "{stop}");

    let run = finish(spawned);
    assert!(
        !project.join(ASK_EFFECT_FILE).exists(),
        "a stopped ask must never grant: {}",
        run.stdout
    );
    assert_eq!(
        run.value["terminal"]["kind"],
        json!("user_cancelled"),
        "{}",
        run.stdout
    );
}

/// The longest a supervised run may outlive its controller.
const SUPERVISOR_GONE_BOUND: Duration = Duration::from_secs(15);

#[test]
fn a_run_whose_controller_dies_stops_itself_within_the_bound() {
    let project = socket_project_dir();
    let project = project.path();
    let socket_home = socket_home();
    let socket = socket_path(&socket_home);
    // With no `--ask-timeout` only the controller's exit can end the parked ask
    // inside the bound, so a run that ignores it fails the bound below.
    let mut spawned = spawn_ask_run(project, Some(&socket), None, true);
    wait_for_pending_ask(&socket, &mut spawned.child);

    // A SIGKILLed controller closes its end of the pipe; dropping it here is
    // the same event at the worker. `finish` drains the run's output while it
    // waits, so a full stdout pipe cannot hold the run open.
    drop(spawned.child.stdin.take());
    let pid = spawned.child.id();
    let (sender, finished) = std::sync::mpsc::channel();
    std::thread::spawn(move || sender.send(finish(spawned)));
    let Ok(run) = finished.recv_timeout(SUPERVISOR_GONE_BOUND) else {
        let _ = Command::new("kill").args(["-9", &pid.to_string()]).status();
        panic!("the run outlived its controller by {SUPERVISOR_GONE_BOUND:?}");
    };

    assert!(
        !project.join(ASK_EFFECT_FILE).exists(),
        "a run without a controller must never grant its ask: {}",
        run.stdout
    );
    assert_eq!(
        run.value["terminal"]["kind"],
        json!("user_cancelled"),
        "{}",
        run.stdout
    );
    assert_eq!(
        run.value["incomplete_reason"],
        json!("interrupted_controller_exit"),
        "{}",
        run.stdout
    );
}

#[test]
fn a_run_stops_when_its_folder_is_no_longer_trusted() {
    use burin_tui_util::workspace_trust::{record_workspace_trust_at, TrustDecision};
    let project = socket_project_dir();
    let project = project.path();
    let socket_home = socket_home();
    let socket = socket_path(&socket_home);
    let ledger = socket_home.path().join("workspace-trust.json");
    let answer = |decision| {
        record_workspace_trust_at(
            &ledger,
            &project.to_string_lossy(),
            decision,
            "2027-01-01T00:00:00Z",
        )
        .expect("record the answer")
    };
    answer(TrustDecision::Trust);
    let mut spawned = spawn_ask_run_with_verifier(
        project,
        Some(&socket),
        None,
        false,
        None,
        Some(ledger.as_path()),
    );
    wait_for_pending_ask(&socket, &mut spawned.child);

    answer(TrustDecision::Distrust);
    let pid = spawned.child.id();
    let (sender, finished) = std::sync::mpsc::channel();
    std::thread::spawn(move || sender.send(finish(spawned)));
    let Ok(run) = finished.recv_timeout(SUPERVISOR_GONE_BOUND) else {
        let _ = Command::new("kill").args(["-9", &pid.to_string()]).status();
        panic!("the run went on for {SUPERVISOR_GONE_BOUND:?} without the folder's trust");
    };

    assert!(
        !project.join(ASK_EFFECT_FILE).exists(),
        "the waiting command must not run: {}",
        run.stdout
    );
    assert!(!run.status.success(), "{}", run.stdout);
    assert_eq!(
        run.value["incomplete_reason"],
        json!("interrupted_trust_taken_away"),
        "{}",
        run.stdout
    );
}

/// The privacy limit is fixed when the engine starts, so a run that may no
/// longer send what it sends has to end. Trust given for this run alone does
/// not exempt it.
#[test]
fn a_run_stops_when_the_privacy_limit_is_tightened() {
    let project = socket_project_dir();
    let project = project.path();
    let socket_home = socket_home();
    let socket = socket_path(&socket_home);
    let config = crate::common::hermetic_burin_home(project).join("config.json");
    let save = |reach: &str| {
        std::fs::create_dir_all(config.parent().unwrap()).unwrap();
        let privacy = json!({"inferenceReach": reach, "allowTrainingDiscounts": false});
        std::fs::write(&config, json!({ "privacy": privacy }).to_string()).unwrap();
    };
    save("anyHosted");
    let mut spawned = spawn_ask_run(project, Some(&socket), None, false);
    wait_for_pending_ask(&socket, &mut spawned.child);

    save("localOnly");
    let pid = spawned.child.id();
    let (sender, finished) = std::sync::mpsc::channel();
    std::thread::spawn(move || sender.send(finish(spawned)));
    let Ok(run) = finished.recv_timeout(SUPERVISOR_GONE_BOUND) else {
        let _ = Command::new("kill").args(["-9", &pid.to_string()]).status();
        panic!("the run went on for {SUPERVISOR_GONE_BOUND:?} under the old limit");
    };

    assert!(
        !project.join(ASK_EFFECT_FILE).exists(),
        "the waiting command must not run: {}",
        run.stdout
    );
    assert!(!run.status.success(), "{}", run.stdout);
    assert_eq!(
        run.value["incomplete_reason"],
        json!("interrupted_privacy_tightened"),
        "{}",
        run.stdout
    );
}

/// `--trust-workspace` is an answer for one run. It was never in the ledger, so
/// what the ledger says cannot take it away.
#[test]
fn a_run_trusted_for_itself_does_not_follow_the_ledger() {
    let project = socket_project_dir();
    let project = project.path();
    let socket_home = socket_home();
    let socket = socket_path(&socket_home);
    let mut spawned = spawn_ask_run(project, Some(&socket), None, false);
    let ask = wait_for_pending_ask(&socket, &mut spawned.child);

    std::thread::sleep(burin_tui_util::workspace_trust::TRUST_POLL * 3);
    answer(
        &socket,
        json!({
            "jsonrpc": "2.0", "id": ask["requestId"],
            "result": {"outcome": "allow", "reason": "fixture controller decision"},
        }),
    );

    let run = finish(spawned);
    assert!(run.status.success(), "{}", run.stdout);
    assert!(project.join(ASK_EFFECT_FILE).exists(), "{}", run.stdout);
}

#[test]
fn without_a_control_socket_the_ask_is_still_refused() {
    // Negative control: the same fixture with no controller keeps the
    // pre-existing refusal. The allow test above proves this fixture's call
    // does run when it is granted.
    let project = socket_project_dir();
    let project = project.path();
    let run = finish(spawn_ask_run(project, None, None, false));
    assert_run_refused_by_host(project, &run);
}

/// The fixture's `run` reached the host as a permission ask and was refused
/// there, rather than the run ending before any tool was reached.
fn assert_run_refused_by_host(project: &Path, run: &Finished) {
    assert!(
        !project.join(ASK_EFFECT_FILE).exists(),
        "a refused ask must never run: {}",
        run.stdout
    );
    let asked = run.value["host_requests"]
        .as_array()
        .expect("host requests")
        .iter()
        .any(|request| request["operation"] == json!("session/request_permission"));
    assert!(asked, "the run never raised the ask: {}", run.stdout);
    let refused = run.value["tool_call_events"]
        .as_array()
        .expect("tool call events")
        .iter()
        .any(|event| {
            event["tool_name"] == json!("run")
                && event["status"] == json!("failed")
                && event["raw_output"]["denial"]["gate"] == json!("host_rejected")
        });
    assert!(
        refused,
        "the run call was not refused by the host: {}",
        run.stdout
    );
}
