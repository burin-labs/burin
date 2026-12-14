//! The coordinator's live spend ceiling follows what its workers hold.

use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use anyhow::Result;
use burin_tui_engine::{AcpClientTransport, Transport};
use burin_tui_host::{BurinHostResponder, HostConfig, WorkersConfig};
use burin_tui_permissions::permission_policy::TrustLevel;
use burin_tui_protocol::{HostResponder, HostResponse};
use serde_json::{json, Value};
use tokio::sync::mpsc::UnboundedReceiver;

use super::CoordinatorCeiling;

/// Every frame the driver sent toward the engine, in order.
#[derive(Default)]
struct Recorded(Mutex<Vec<Value>>);

impl Transport for Recorded {
    fn send(&self, frame: Value) -> Result<()> {
        self.0.lock().unwrap().push(frame);
        Ok(())
    }

    fn take_frames(&mut self) -> Option<UnboundedReceiver<String>> {
        None
    }
}

impl AcpClientTransport for Recorded {
    fn next_id(&self) -> u64 {
        1
    }
}

impl Recorded {
    /// The re-arms and host answers sent since the last call, as
    /// `set_budget:<usd>` or `answer:<id>`.
    fn drain(&self) -> Vec<String> {
        std::mem::take(&mut *self.0.lock().unwrap())
            .into_iter()
            .map(|frame| match frame["method"].as_str() {
                Some("session/set_budget") => {
                    assert_eq!(frame["params"]["sessionId"], json!("coordinator"));
                    assert!(frame["params"].get("llm_tokens").is_none(), "{frame}");
                    let usd = frame["params"]["llm_cost_usd"].as_f64().unwrap();
                    format!("set_budget:{usd:.2}")
                }
                _ => format!("answer:{}", frame["id"]),
            })
            .collect()
    }
}

fn git(dir: &Path, args: &[&str]) {
    let status = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["-c", "user.name=f", "-c", "user.email=f@example.com"])
        .args(["-c", "commit.gpgsign=false"])
        .args(args)
        .status()
        .unwrap();
    assert!(status.success(), "git {args:?}");
}

/// A run whose ceiling is $1, in a checkout whose `origin` has a default
/// branch, with a worker that reports $0.05 and exits.
#[cfg(unix)]
fn coordinator(repo: &Path, root: &Path) -> BurinHostResponder {
    use std::os::unix::fs::PermissionsExt;

    git(repo, &["init", "--quiet", "--initial-branch=main"]);
    std::fs::write(repo.join("README.md"), "fixture\n").unwrap();
    git(repo, &["add", "README.md"]);
    git(repo, &["commit", "--quiet", "-m", "fixture"]);
    let origin = repo.join("origin.git");
    git(
        repo,
        &["clone", "--quiet", "--bare", ".", &origin.to_string_lossy()],
    );
    git(
        repo,
        &["remote", "add", "origin", &origin.to_string_lossy()],
    );
    git(repo, &["fetch", "--quiet", "origin"]);
    git(repo, &["remote", "set-head", "origin", "main"]);
    let worker: PathBuf = root.join("worker.sh");
    std::fs::write(
        &worker,
        "#!/bin/sh\necho '{\"usage\":{\"total_cost_usd\":0.05}}'\n",
    )
    .unwrap();
    std::fs::set_permissions(&worker, std::fs::Permissions::from_mode(0o755)).unwrap();
    BurinHostResponder::with_config(
        repo,
        HostConfig {
            explicit_workspace_trust: Some(TrustLevel::Trusted),
            workers: WorkersConfig {
                pool_ceiling_usd: Some(1.0),
                root: Some(root.join("pool")),
                binary: Some(worker),
                launch_hook: None,
            },
            ..HostConfig::default()
        },
    )
}

fn workers(op: &str, args: Value) -> Value {
    json!({"name": format!("workers.{op}"), "args": args})
}

/// The re-arm reaches Harn ahead of the answer to the call that reserved the
/// worker, so the coordinator cannot spend the reservation before its ceiling
/// drops; a worker that finished under its cap gives the rest back.
#[cfg(unix)]
#[test]
fn the_coordinator_ceiling_drops_before_the_start_is_answered_and_recovers_after() {
    let repo = tempfile::tempdir().unwrap();
    let root = tempfile::tempdir().unwrap();
    let responder = coordinator(repo.path(), root.path());
    let transport = Recorded::default();
    let ceiling = CoordinatorCeiling::new("coordinator".into(), Some(1.0));

    let start = workers(
        "start",
        json!({"id": "w", "task": "anything", "spend_cap_usd": 0.4}),
    );
    ceiling
        .pump(&transport, &responder, json!(1), "host/call", &start)
        .unwrap();
    assert_eq!(transport.drain(), ["set_budget:0.60", "answer:1"]);

    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        let HostResponse::Ok(status) =
            responder.respond("host/call", &workers("status", json!({"id": "w"})))
        else {
            panic!("status refused");
        };
        if status["state"] == json!("finished") {
            break;
        }
        assert!(Instant::now() < deadline, "the worker never finished");
        std::thread::sleep(Duration::from_millis(50));
    }
    let list = workers("list", json!({}));
    ceiling
        .pump(&transport, &responder, json!(2), "host/call", &list)
        .unwrap();
    assert_eq!(transport.drain(), ["set_budget:0.95", "answer:2"]);

    // An unchanged ceiling sends nothing extra.
    ceiling
        .pump(&transport, &responder, json!(3), "host/call", &list)
        .unwrap();
    assert_eq!(transport.drain(), ["answer:3"]);
}

/// A run with no ceiling starts no workers, so it never re-arms.
#[test]
fn a_run_with_no_ceiling_never_re_arms() {
    let project = tempfile::tempdir().unwrap();
    let responder = BurinHostResponder::with_config(project.path(), HostConfig::default());
    let transport = Recorded::default();
    let ceiling = CoordinatorCeiling::new("coordinator".into(), None);
    let start = workers("start", json!({"task": "anything", "spend_cap_usd": 0.4}));
    ceiling
        .pump(&transport, &responder, json!(1), "host/call", &start)
        .unwrap();
    assert_eq!(transport.drain(), ["answer:1"]);
}
