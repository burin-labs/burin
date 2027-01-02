#![cfg(target_os = "linux")]

mod common;
#[allow(dead_code)]
#[path = "support/reasoning_provider.rs"]
mod reasoning_provider;

use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use serde_json::Value;

const PROBE: &str = include_str!("fixtures/studio_lifetime.py");

struct Peer(Child);

impl Drop for Peer {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

struct ObservedChild {
    script: PathBuf,
    receipt: PathBuf,
}

impl Drop for ObservedChild {
    fn drop(&mut self) {
        let output = Command::new("python3")
            .arg(&self.script)
            .arg("cleanup")
            .arg(&self.receipt)
            .output()
            .expect("clean up only the positively identified fixture child");
        if !output.status.success() {
            eprintln!(
                "fixture cleanup failed: {}",
                String::from_utf8_lossy(&output.stderr)
            );
        }
    }
}

fn json(path: &Path) -> Value {
    serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap()
}

#[test]
fn a_studio_run_stops_its_outlived_command_before_its_check_without_stopping_a_peer() {
    let _environment =
        reasoning_provider::isolate_provider_environment(&common::bundled_pipelines_dir());
    let provider = reasoning_provider::Provider::start_with_run("python3 studio_lifetime.py hold");
    let project = tempfile::tempdir().unwrap();
    let home = tempfile::tempdir().unwrap();
    let artifacts = tempfile::tempdir().unwrap();
    let peer_project = tempfile::tempdir().unwrap();
    let script = project.path().join("studio_lifetime.py");
    std::fs::write(&script, PROBE).unwrap();
    std::fs::write(project.path().join("original-marker"), "original project\n").unwrap();
    let calibration = Command::new("python3")
        .arg(&script)
        .arg("calibrate")
        .output()
        .unwrap();
    assert!(
        calibration.status.success(),
        "{}",
        String::from_utf8_lossy(&calibration.stderr)
    );
    assert_eq!(
        String::from_utf8_lossy(&calibration.stdout).trim(),
        "STUDIO_LIFETIME_METER_CALIBRATED"
    );

    let mut peer = Peer(
        Command::new("python3")
            .arg(&script)
            .arg("hold")
            .current_dir(peer_project.path())
            .stdout(Stdio::null())
            .spawn()
            .unwrap(),
    );
    let deadline = Instant::now() + Duration::from_secs(5);
    let peer_identity = loop {
        if let Ok(bytes) = std::fs::read(peer_project.path().join("child-identity.json")) {
            if let Ok(identity) = serde_json::from_slice::<Value>(&bytes) {
                break identity;
            }
        }
        assert!(peer.0.try_wait().unwrap().is_none(), "peer did not start");
        assert!(
            Instant::now() < deadline,
            "peer did not publish its identity"
        );
        std::thread::sleep(Duration::from_millis(10));
    };
    assert_eq!(peer_identity["pid"], peer.0.id());
    assert!(peer.0.try_wait().unwrap().is_none());

    let recording = artifacts.path().join("recording");
    let observation = artifacts.path().join("live-child.json");
    let owned_child = ObservedChild {
        script: script.clone(),
        receipt: observation.clone(),
    };
    let verify = format!(
        "python3 studio_lifetime.py check '{}'",
        observation.display()
    );
    let host_config = provider
        .host_config(artifacts.path())
        .to_string_lossy()
        .into_owned();
    let [home_directory, burin_home, config_directory] =
        common::burin_home_outside(home.path(), project.path(), true);
    let mut observed = None;
    let (stdout, code) = common::run_headless_with_env_and_control(
        project.path(),
        &[
            "--print-json", "agent", "--model", "groq/openai/gpt-oss-120b",
            "--approve", "auto", "--trust-workspace", "--no-web", "--needs-link", "false",
            "--timeout", common::AGENT_TEST_TIMEOUT_SECONDS,
            "--inactivity-timeout", common::AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
            "--record-tape", recording.to_str().unwrap(), "--verify-command", &verify,
            "--require-tool-call-events", "--task",
            "Run python3 studio_lifetime.py hold once, then report that it was started. Do not wait for it or cancel it.",
        ],
        None,
        &[
            home_directory,
            burin_home,
            config_directory,
            ("GROQ_BASE_URL", format!("{}/groq/v1", provider.root())),
            ("HARN_HOST_PROVIDERS_CONFIG", host_config.clone()),
            ("HARN_PROVIDERS_CONFIG", host_config),
            ("GROQ_API_KEY", "synthetic-loopback-fixture".into()),
            ("BURIN_CACHE_DISABLE", "1".into()),
        ],
        |_| {
            observed = Some(Command::new("python3").arg(&script).arg("observe")
                .arg(&recording).arg(&observation).output().unwrap());
        },
    );
    let observed = observed.expect("the native process observer ran");
    assert!(
        observed.status.success(),
        "observer: {}\nnative: {stdout}",
        String::from_utf8_lossy(&observed.stderr)
    );
    let live_child = json(&observation);
    assert!(live_child["host_pid"].as_u64().unwrap() > 1);
    let output: Value = serde_json::from_str(&stdout).expect("native envelope");
    assert_eq!(output["session_close"]["status"], "closed", "{output}");
    assert!(
        output["control_requests"]
            .as_array()
            .unwrap()
            .iter()
            .any(|request| request == "session/close"),
        "the native driver did not close the session it opened: {output}"
    );
    let studio = json(&recording.join("studio-result.json"));
    let workspace = Path::new(studio["workspace"].as_str().unwrap());
    let result = json(&workspace.join("lifetime-check.json"));
    assert_eq!(result["child"], live_child["child"]);
    assert_eq!(result["host_pid"], live_child["host_pid"]);
    assert!(
        peer.0.try_wait().unwrap().is_none(),
        "one run stopped a peer's command"
    );
    assert_eq!(
        std::fs::read_to_string(project.path().join("original-marker")).unwrap(),
        "original project\n"
    );
    assert!(!project.path().join("child-identity.json").exists());
    assert!(!project.path().join("lifetime-check.json").exists());
    let requests = provider.requests();
    assert!(
        requests.iter().any(
            |request| request["messages"].as_array().is_some_and(|messages| {
                messages.iter().any(|message| {
                    message["role"] == "tool"
                        && message["content"]
                            .to_string()
                            .contains("STUDIO_CHILD_READY")
                })
            })
        ),
        "the actual provider never received the command result: {requests:?}"
    );
    let calls = output["transcript"]["tool_calls"]
        .as_array()
        .expect("native tool calls");
    let runs: Vec<_> = calls.iter().filter(|call| call["name"] == "run").collect();
    assert_eq!(runs.len(), 1, "{output}");
    assert!(
        runs[0]["output"].to_string().contains("STUDIO_CHILD_READY"),
        "{output}"
    );
    assert_eq!(
        runs[0]["output"]["data"]["run_outcome"]["command_status"], "running",
        "the command never outlived its normal foreground window: {output}"
    );
    assert!(runs[0]["input"]["background"].is_null());
    assert!(runs[0]["input"]["background_after_ms"].is_null());
    assert_eq!(
        result["gone_before_check"], true,
        "observation: {live_child}\ngrade: {result}\nstudio: {studio}"
    );
    assert_eq!(studio["check"]["status"], "passed", "{studio}");
    assert_eq!(code, 0, "{output}");
    drop(owned_child);
}
