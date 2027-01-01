//! The `workers.*` host capability, driven through the host responder against
//! real `burin headless agent` worker processes.
//!
//! Each worker is the forwarded-ask fixture from [`super::forwarded_asks`],
//! committed into a repository whose `origin` the pool creates worktrees
//! from. The ask parks every worker at a known point, so the tests can act on
//! a pool whose workers are all mid-run: stop all of them, or answer one.

use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Arc;

use burin_tui_host::{BurinHostResponder, HostConfig, WorkerLaunchHook, WorkersConfig};
use burin_tui_permissions::permission_policy::TrustLevel;
use burin_tui_protocol::{HostResponder, HostResponse};

use super::forwarded_asks::{write_ask_mock, ASK_EFFECT_FILE, ASK_TASK};
use super::*;

struct Pool {
    responder: BurinHostResponder,
    _project: tempfile::TempDir,
    _root: tempfile::TempDir,
}

fn git(dir: &Path, args: &[&str]) {
    let status = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args([
            "-c",
            "user.name=fixture",
            "-c",
            "user.email=fixture@example.com",
        ])
        .args(["-c", "commit.gpgsign=false"])
        .args(args)
        .status()
        .expect("run git");
    assert!(status.success(), "git {args:?} failed in {}", dir.display());
}

/// A checkout that carries the ask fixture on its checked-out commit.
fn pool() -> Pool {
    pool_with(
        write_ask_mock,
        &[".burin/permission-policy.json", "ask_effect.py"],
    )
}

/// Workers that each spend their run in one long `run` call, so every one of
/// them is mid-turn and answering its control socket when the pool acts.
fn write_busy_mock(dir: &Path) -> PathBuf {
    std::fs::write(dir.join("busy.py"), "import time\ntime.sleep(20)\n")
        .expect("write busy fixture");
    write_mock(
        dir,
        "llm-mock-busy-worker.jsonl",
        &with_completion_judge(
            [
                llm_mock_auxiliary_absorber(),
                json!({
                    "id": "busy-run",
                    "scope": "agent.main",
                    "consume": "once",
                    "match": "*",
                    "tool_calls": [{"name": "run", "arguments": {"command": "python3 busy.py"}}]
                }),
                done_row("done"),
            ],
            "The fixture command finished.",
        ),
    )
}

/// A pool over a checkout whose committed fixture `write` lays down, with
/// `tracked` the files to commit.
fn pool_with(write: fn(&Path) -> PathBuf, tracked: &[&str]) -> Pool {
    let project = socket_project_dir();
    let dir = project.path().to_path_buf();
    let mock_path = write(&dir);
    let catalog = write_provider_catalog_with_tool_support(
        &dir,
        "provider-catalog.json",
        true,
        false,
        "native",
    );
    git(&dir, &["init", "--quiet", "--initial-branch=main"]);
    let mut add = vec!["add", "--force"];
    add.extend_from_slice(tracked);
    git(&dir, &add);
    git(&dir, &["commit", "--quiet", "-m", "fixture"]);
    let origin = dir.join("origin.git");
    git(
        &dir,
        &["clone", "--quiet", "--bare", ".", &origin.to_string_lossy()],
    );
    git(
        &dir,
        &["remote", "add", "origin", &origin.to_string_lossy()],
    );
    git(&dir, &["fetch", "--quiet", "origin"]);
    git(&dir, &["remote", "set-head", "origin", "main"]);

    let root = tempfile::Builder::new()
        .prefix("burin-workers-")
        .tempdir()
        .expect("create worker root");
    let lane = Arc::new(acquire_headless_process_lane());
    let hermetic_project = dir.clone();
    let launch = move |command: &mut Command| {
        command
            .args(["--model", "fixture-fast", "--timeout"])
            .arg(AGENT_TEST_TIMEOUT_SECONDS)
            .arg("--inactivity-timeout")
            .arg(AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS)
            .arg("--llm-mock")
            .arg(&mock_path)
            .env("BURIN_PIPELINE_DIR", bundled_pipelines_dir())
            .env("BURIN_SKIP_KEYCHAIN", "1")
            .env("BURIN_TEST_KEYS_ONLY", "1")
            .env("BURIN_PROVIDER_CATALOG", &catalog);
        with_hermetic_burin_home(command, &hermetic_project);
        with_hermetic_harn_roots(command, &hermetic_project);
        lane.apply_isolation(command);
    };
    let responder = BurinHostResponder::with_config(
        &dir,
        HostConfig {
            explicit_workspace_trust: Some(TrustLevel::Trusted),
            workers: WorkersConfig {
                pool_ceiling_usd: Some(1.0),
                root: Some(root.path().to_path_buf()),
                binary: Some(PathBuf::from(env!("CARGO_BIN_EXE_burin"))),
                launch_hook: Some(WorkerLaunchHook(Arc::new(launch))),
            },
            ..HostConfig::default()
        },
    );
    Pool {
        responder,
        _project: project,
        _root: root,
    }
}

fn workers(pool: &Pool, op: &str, args: Value) -> Result<Value, String> {
    match pool.responder.respond(
        "host/call",
        &json!({ "name": format!("workers.{op}"), "args": args }),
    ) {
        HostResponse::Ok(value) => Ok(value),
        HostResponse::Err { message, .. } => Err(message),
    }
}

fn start(pool: &Pool, id: &str) -> Value {
    workers(
        pool,
        "start",
        json!({ "id": id, "task": ASK_TASK, "spend_cap_usd": 0.4 }),
    )
    .unwrap_or_else(|error| panic!("start {id}: {error}"))
}

/// Block until the worker forwards its ask, and return the ask.
fn wait_for_ask(pool: &Pool, id: &str) -> Value {
    let deadline = Instant::now() + READY_TIMEOUT;
    let mut last = Value::Null;
    while Instant::now() < deadline {
        last = workers(pool, "status", json!({ "id": id })).expect("status");
        assert_eq!(
            last["state"],
            json!("running"),
            "worker {id} finished before it forwarded an ask: {last}"
        );
        if let Some(ask) = last["live"]["pendingAsks"]
            .as_array()
            .and_then(|asks| asks.first())
        {
            return ask.clone();
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    panic!("worker {id} never forwarded an ask; last status: {last}");
}

fn wait_for_result(pool: &Pool, id: &str) -> Value {
    let deadline = Instant::now() + READY_TIMEOUT;
    while Instant::now() < deadline {
        let status = workers(pool, "status", json!({ "id": id })).expect("status");
        if status["state"] == json!("finished") {
            return status;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    panic!("worker {id} never finished");
}

fn envelope(status: &Value) -> Value {
    let path = status["result_path"].as_str().expect("result path");
    let text = std::fs::read_to_string(path).expect("read worker envelope");
    serde_json::from_str(text.trim()).expect("worker envelope is JSON")
}

#[test]
fn stopping_the_pool_stops_every_worker_and_no_tool_call_starts_after() {
    let pool = pool();
    let ids = ["alpha", "beta"];
    for id in ids {
        start(&pool, id);
    }
    for id in ids {
        wait_for_ask(&pool, id);
    }
    // Both running workers hold their caps against the coordinator's ceiling.
    let held = pool.responder.coordinator_spend_ceiling_usd().unwrap();
    assert!((held - 0.2).abs() < 1e-9, "{held}");

    let stop = workers(&pool, "stop", json!({})).expect("stop the pool");
    assert_eq!(stop["pool_stopped"], json!(true), "{stop}");
    for receipt in stop["workers"].as_array().expect("stop receipts") {
        assert_eq!(receipt["delivery"], json!("accepted"), "{stop}");
    }
    let refused = workers(&pool, "start", json!({ "task": ASK_TASK }));
    assert!(
        refused
            .as_ref()
            .is_err_and(|error| error.contains("stopped")),
        "a stopped pool must refuse new workers: {refused:?}"
    );

    let mut spent = 0.0;
    for id in ids {
        let status = wait_for_result(&pool, id);
        assert_eq!(status["result"]["status"], json!("stopped"), "{status}");
        // A stopped worker reports what it spent, so its reservation shrinks
        // to that instead of staying held.
        spent += status["result"]["spend_usd"]
            .as_f64()
            .unwrap_or_else(|| panic!("stopped worker {id} reported no spend: {status}"));
        let worktree = PathBuf::from(status["worktree"].as_str().expect("worktree"));
        assert!(
            !worktree.join(ASK_EFFECT_FILE).exists(),
            "worker {id}'s parked call ran after the stop: {status}"
        );
        let run = envelope(&status);
        assert_eq!(run["terminal"]["kind"], json!("user_cancelled"), "{run}");
        // The parked `run` is the only tool call the fixture makes. Anything
        // that started after it would be work the stop failed to end.
        let started_after: Vec<&Value> = run["tool_call_events"]
            .as_array()
            .expect("tool call events")
            .iter()
            .filter(|event| event["tool_call_id"] != run["tool_call_events"][0]["tool_call_id"])
            .collect();
        assert!(
            started_after.is_empty(),
            "worker {id} started a tool call after the stop: {started_after:?}"
        );
    }
    let returned = pool.responder.coordinator_spend_ceiling_usd().unwrap();
    assert!(
        (returned - (1.0 - spent)).abs() < 1e-9,
        "the stopped pool kept a reservation: ceiling {returned}, spent {spent}"
    );
}

const ORPHAN_PARENT_ENV: &str = "BURIN_TEST_ORPHAN_PARENT";
const ORPHAN_EXIT_BOUND: Duration = Duration::from_secs(20);

/// The parent half of the orphan test, run as its own process by
/// [`a_worker_whose_parent_is_killed_exits_on_its_own`]: start one worker, wait
/// until it is parked mid-run, report its pid, and wait to be killed.
#[test]
#[ignore = "run only as the orphan test's parent process"]
fn orphan_parent_process() {
    if std::env::var_os(ORPHAN_PARENT_ENV).is_none() {
        return;
    }
    let pool = pool();
    let status = start(&pool, "orphan");
    wait_for_ask(&pool, "orphan");
    println!("WORKER_PID={}", status["pid"]);
    std::thread::sleep(READY_TIMEOUT * 4);
}

fn process_alive(pid: libc::pid_t) -> bool {
    // SAFETY: signal 0 only checks that `pid` exists; it delivers nothing.
    unsafe { libc::kill(pid, 0) == 0 }
}

/// SIGKILL gives the parent no chance to stop anything. The only thing the
/// worker sees is its controller's end of stdin closing, and that alone must
/// end it within a bounded time instead of leaving it running unsupervised.
#[test]
fn a_worker_whose_parent_is_killed_exits_on_its_own() {
    use std::io::BufRead;
    // The parent's temporary project and worker root live under this directory,
    // so they are removed even though the parent never runs its own cleanup.
    let scratch = tempfile::tempdir().expect("scratch dir");
    let mut parent = Command::new(std::env::current_exe().expect("test binary"))
        .args([
            "--exact",
            "control_socket::workers_pool::orphan_parent_process",
            "--ignored",
            "--nocapture",
            "--test-threads=1",
        ])
        .env(ORPHAN_PARENT_ENV, "1")
        .env("TMPDIR", scratch.path())
        .stdout(std::process::Stdio::piped())
        .spawn()
        .expect("spawn the parent process");
    let stdout = parent.stdout.take().expect("parent stdout");
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        for line in std::io::BufReader::new(stdout)
            .lines()
            .map_while(Result::ok)
        {
            // libtest prints `test <name> ... ` on the same line first.
            if let Some((_, pid)) = line.split_once("WORKER_PID=") {
                let _ = tx.send(pid.trim().parse::<libc::pid_t>().expect("worker pid"));
            }
        }
    });
    let worker = rx
        .recv_timeout(READY_TIMEOUT * 2)
        .expect("the parent never reported a parked worker");
    assert!(process_alive(worker), "worker {worker} is not running yet");

    parent.kill().expect("SIGKILL the parent");
    parent.wait().expect("reap the parent");
    let killed_at = Instant::now();
    while process_alive(worker) && killed_at.elapsed() < ORPHAN_EXIT_BOUND {
        std::thread::sleep(Duration::from_millis(100));
    }
    let alive = process_alive(worker);
    if alive {
        // SAFETY: the worker is this test's own grandchild.
        unsafe { libc::kill(worker, libc::SIGKILL) };
    }
    assert!(
        !alive,
        "worker {worker} outlived its killed parent by {ORPHAN_EXIT_BOUND:?}"
    );
}

#[test]
fn an_answered_ask_runs_in_the_worker_s_own_worktree_and_reads_not_landed() {
    let pool = pool();
    start(&pool, "solo");
    let ask = wait_for_ask(&pool, "solo");
    let request_id = ask["requestId"].as_str().expect("ask request id");
    workers(
        &pool,
        "answer",
        json!({ "id": "solo", "request_id": request_id, "outcome": "allow" }),
    )
    .expect("answer the ask");

    let status = wait_for_result(&pool, "solo");
    let worktree = PathBuf::from(status["worktree"].as_str().expect("worktree"));
    assert!(
        worktree.join(ASK_EFFECT_FILE).exists(),
        "the allowed call never ran in the worker's worktree: {status}"
    );
    assert!(
        !pool._project.path().join(ASK_EFFECT_FILE).exists(),
        "the worker wrote into the shared checkout"
    );
    // The run completed, but it ran no check and committed nothing: its edit
    // is in the worktree, not on the worker branch a merge reads, so it must
    // never read as done.
    assert_eq!(status["result"]["status"], json!("failed"), "{status}");
    assert_eq!(
        status["result"]["reason"],
        json!("nothing_landed"),
        "{status}"
    );
    assert_eq!(status["result"]["diff"]["commits"], json!(0), "{status}");
    // The events file keeps the same classified result after the pool is gone.
    let events = std::fs::read_to_string(status["events_path"].as_str().expect("events path"))
        .expect("read worker events");
    let finished: Value = events
        .lines()
        .filter_map(|line| serde_json::from_str::<Value>(line).ok())
        .find(|event| event["event"] == json!("finished") && event["id"] == json!("solo"))
        .expect("a finished event for the worker");
    assert_eq!(finished["result"], status["result"], "{events}");
    assert_eq!(
        status["result"]["branch"],
        json!("burin-worker/solo"),
        "{status}"
    );
}

/// The pass-6 defect path: with the ceiling fully reserved by workers it
/// just started, a coordinator's next start must make room by lowering their
/// live caps rather than be refused. Pass 6 refused it because the others had
/// no session yet to lower. The unit test proved the division against a fake
/// socket; this one drives real worker processes, so reading each worker's
/// spend and lowering its ceiling both go through the real control path.
#[test]
fn a_start_on_a_full_pool_makes_room_from_workers_still_starting() {
    let pool = pool_with(write_busy_mock, &["busy.py"]);
    for id in ["alpha", "beta"] {
        workers(
            &pool,
            "start",
            json!({ "id": id, "task": "Run the busy fixture.", "spend_cap_usd": 0.4 }),
        )
        .unwrap_or_else(|error| panic!("start {id}: {error}"));
    }
    // No wait for the two to reach a session: the coordinator starts its
    // workers back to back, so the third start finds the others still
    // starting, as every pass-6 start did.
    let third = workers(
        &pool,
        "start",
        json!({ "id": "gamma", "task": "Run the busy fixture." }),
    );
    let third = third.unwrap_or_else(|error| panic!("the third start was refused: {error}"));
    let cap = third["spend_cap_usd"].as_f64().expect("cap");
    assert!(cap >= 0.05 - 1e-9, "{third}");
    let held = pool.responder.coordinator_spend_ceiling_usd().unwrap();
    for id in ["alpha", "beta"] {
        let status = workers(&pool, "status", json!({ "id": id })).expect("status");
        let lowered = status["spend_cap_usd"].as_f64().expect("cap");
        assert!(lowered < 0.4 - 1e-9, "{id} was not lowered: {status}");
    }
    assert!(held > 0.0, "{held}");
    let _ = workers(&pool, "stop", json!({}));
}
