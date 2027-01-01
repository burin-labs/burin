//! A stopped attended coordinator keeps its reply and its tool-call records.
//!
//! Harn publishes a toolless reply only when the session finalizes, and an
//! attended coordinator idles between replies instead of finalizing, so a run a
//! controller stopped once reported an empty `assistant_text`. The bench counts
//! a run's replies and the questions it asked from the envelope, so both the
//! reply and the tool calls must survive the stop.

use super::*;

const COORDINATOR_TASK: &str = "Tell me what is running.";
const COORDINATOR_REPLY: &str = "Nothing is running yet, so there is nothing to report.";

fn write_coordinator_mock(dir: &Path) -> PathBuf {
    write_mock(
        dir,
        "llm-mock-coordinator-stop.jsonl",
        &with_completion_judge(
            [
                llm_mock_auxiliary_absorber(),
                json!({
                    "id": "status",
                    "scope": "agent.main",
                    "consume": "once",
                    "match": "*",
                    // Priced, so a ceiling lowered to the run's spend binds.
                    "simulated_cost_usd": 0.05,
                    "tool_calls": [{"name": "worker_status", "arguments": {}}]
                }),
                json!({
                    "id": "reply",
                    "scope": "agent.main",
                    "consume": "sticky",
                    "match": "*",
                    "simulated_cost_usd": 0.05,
                    "text": COORDINATOR_REPLY
                }),
            ],
            COORDINATOR_REPLY,
        ),
    )
}

fn spawn_coordinator(project: &Path, socket: &Path) -> Spawned {
    let mock_path = write_coordinator_mock(project);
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
            "--assistant",
            "--model",
            "fixture-fast",
            "--approve",
            "auto",
            "--trust-workspace",
            "--no-web",
            // The pool's ceiling: without one the run offers no workers and
            // is not a coordinator at all.
            "--max-spend-usd",
            "1",
            "--timeout",
            AGENT_TEST_TIMEOUT_SECONDS,
            "--inactivity-timeout",
            AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
        ])
        .arg("--llm-mock")
        .arg(&mock_path)
        .arg("--control-socket")
        .arg(socket)
        .arg("--task")
        .arg(COORDINATOR_TASK)
        .env("BURIN_PIPELINE_DIR", bundled_pipelines_dir())
        .env("BURIN_SKIP_KEYCHAIN", "1")
        .env("BURIN_PROVIDER_CATALOG", &catalog)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    with_hermetic_burin_home(&mut command, project);
    with_hermetic_harn_roots(&mut command, project);
    lane.apply_isolation(&mut command);
    Spawned {
        child: command.spawn().expect("spawn burin headless coordinator"),
        _lane: lane,
    }
}

/// Block until the coordinator has called its tool and written its reply:
/// two model calls, the second of them toolless.
fn wait_for_reply(socket: &Path, child: &mut Child) -> String {
    let deadline = Instant::now() + READY_TIMEOUT;
    let mut last = Value::Null;
    while Instant::now() < deadline {
        if let Ok(Some(status)) = child.try_wait() {
            panic!(
                "the coordinator exited ({status}) instead of idling; last status: {last}; \
                 child stderr: {}; child stdout: {}",
                drain(child.stderr.take()),
                drain(child.stdout.take()),
            );
        }
        if socket.exists() && UnixStream::connect(socket).is_ok() {
            if let Some(result) = call(socket, "session/list", json!({})).get("result") {
                last = result.clone();
                let settled = result["settledToolCalls"].as_u64().unwrap_or(0);
                let calls = result["spend"]["modelCalls"].as_u64().unwrap_or(0);
                if settled >= 1 && calls >= 2 {
                    if let Some(session_id) = result["sessionId"].as_str() {
                        return session_id.to_string();
                    }
                }
            }
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    panic!("the coordinator never replied after its tool call; last status: {last}");
}

#[test]
fn a_stopped_coordinator_keeps_its_reply_and_tool_calls() {
    let project = socket_project_dir();
    let project = project.path();
    let socket_home = socket_home();
    let socket = socket_path(&socket_home);
    let mut spawned = spawn_coordinator(project, &socket);
    let session_id = wait_for_reply(&socket, &mut spawned.child);
    // An attended coordinator idles after replying; only the stop ends it.
    std::thread::sleep(Duration::from_secs(2));
    assert!(
        spawned
            .child
            .try_wait()
            .expect("poll coordinator")
            .is_none(),
        "an attended coordinator must idle, not end, after its reply"
    );
    let stop = call(
        &socket,
        "session/cancel",
        json!({ "sessionId": session_id }),
    );
    assert_eq!(stop["result"]["delivery"], json!("accepted"), "{stop}");

    let run = finish(spawned).value;
    assert_eq!(run["terminal"]["kind"], json!("user_cancelled"), "{run}");
    assert_eq!(run["assistant_text"], json!(COORDINATOR_REPLY), "{run}");
    let names: Vec<&str> = run["tool_calls"]
        .as_array()
        .expect("tool_calls")
        .iter()
        .filter_map(|call| call.as_str().or_else(|| call["name"].as_str()))
        .collect();
    assert_eq!(names, ["worker_status"], "{run}");
    let events = run["tool_call_events"]
        .as_array()
        .expect("tool_call_events");
    assert!(
        events
            .iter()
            .any(|event| event["status"] == json!("completed")),
        "the tool call's completed record was dropped: {run}"
    );
}

/// The worker pool re-divides one ceiling among running workers by lowering
/// each one's live Harn ceiling over its control socket. A lowered ceiling
/// must bind the run's next model call, not just be acknowledged: here the
/// idle coordinator's ceiling is lowered to what it has already spent, then a
/// steer asks for one more turn, and the run ends on the spend ceiling.
/// The stop test above is the negative control: the same idle run, never
/// lowered, keeps idling until it is stopped.
#[test]
fn a_ceiling_lowered_over_the_socket_binds_the_next_model_call() {
    let project = socket_project_dir();
    let project = project.path();
    let socket_home = socket_home();
    let socket = socket_path(&socket_home);
    let mut spawned = spawn_coordinator(project, &socket);
    let session_id = wait_for_reply(&socket, &mut spawned.child);
    let status = call(&socket, "session/list", json!({}));
    let spent = status["result"]["spend"]["knownCostUsd"]
        .as_f64()
        .unwrap_or(0.0);
    let lowered = call(
        &socket,
        "session/set_budget",
        json!({ "llm_cost_usd": spent }),
    );
    assert_eq!(
        lowered["result"]["delivery"],
        json!("accepted"),
        "{lowered}"
    );
    let steer = call(
        &socket,
        "session/prompt",
        burin_tui_protocol::session_prompt_delivery_params(
            &session_id,
            burin_tui_protocol::PromptDelivery::Steer,
            vec![json!({"type": "text", "text": "Check again."})],
            Some("after-lowered-ceiling"),
            None,
        ),
    );
    assert!(steer.get("result").is_some(), "{steer}");
    let run = finish(spawned).value;
    assert!(spent > 0.0, "the fixture's calls are priced: {status}");
    assert_eq!(run["terminal"]["kind"], json!("policy_budget"), "{run}");
    assert!(
        !run["budget_exhausted"].is_null(),
        "the lowered ceiling never bound a model call (spent {spent}): {run}"
    );
}
