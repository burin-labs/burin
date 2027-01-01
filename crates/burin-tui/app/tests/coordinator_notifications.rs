//! Configured assistant notifications through the real headless command and tty.
#![cfg(unix)]

use std::fs::File;
use std::io::Read;
use std::os::fd::{FromRawFd, OwnedFd};
use std::process::Stdio;

use serde_json::{json, Value};

mod common;

fn stderr_terminal() -> (File, OwnedFd) {
    unsafe {
        let master = libc::posix_openpt(libc::O_RDWR | libc::O_NOCTTY);
        assert!(master >= 0);
        let master = File::from_raw_fd(master);
        use std::os::fd::AsRawFd;
        assert_eq!(libc::grantpt(master.as_raw_fd()), 0);
        assert_eq!(libc::unlockpt(master.as_raw_fd()), 0);
        let name = libc::ptsname(master.as_raw_fd());
        assert!(!name.is_null());
        let slave = libc::open(name, libc::O_RDWR | libc::O_NOCTTY);
        assert!(slave >= 0);
        (master, OwnedFd::from_raw_fd(slave))
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum TurnCase {
    Ready,
    Question,
    SpendLimit,
}

fn run_case(assistant: bool, scenario: TurnCase, enabled: bool, silent: bool) -> (Value, String) {
    let root = tempfile::tempdir().unwrap();
    let project = root.path().join("notification-project");
    std::fs::create_dir(&project).unwrap();
    common::init_seed_repo(&project);
    let catalog = common::write_provider_catalog_with_tool_support(
        &project,
        "catalog.json",
        true,
        false,
        "native",
    );
    let mut rows = vec![
        common::mock_header(),
        json!({"id": "aux", "scope": "default", "consume": "sticky", "match": "*", "text": "generic"}),
    ];
    if scenario == TurnCase::Question {
        rows.push(json!({"id": "question", "scope": "agent.main", "consume": "once", "match": "*",
            "tool_calls": [{"name": "ask_user", "arguments": {"question": "Which output format?"}}]}));
    }
    if scenario == TurnCase::SpendLimit {
        rows.push(
            json!({"id": "budget", "scope": "agent.main", "consume": "once", "match": "*",
            "simulated_cost_usd": 1.0,
            "tool_calls": [{"name": "read", "arguments": {"path": "README.md"}}]}),
        );
    }
    rows.push(json!({"id": "done", "scope": "agent.main", "consume": "sticky", "match": "*", "text": "Ready."}));
    let mock = project.join("notify-mock.jsonl");
    let body = rows
        .iter()
        .map(|row| format!("{row}\n"))
        .collect::<String>();
    std::fs::write(&mock, body).unwrap();
    let lane = common::acquire_headless_process_lane();
    let mut command = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"));
    command
        .arg("headless")
        .arg("--project")
        .arg(&project)
        .args([
            "--print-json",
            "agent",
            "--model",
            "fixture-fast",
            "--approve",
            "auto",
            "--no-web",
            "--timeout",
            "30",
        ])
        .arg("--llm-mock")
        .arg(&mock)
        .args(["--task", "Say ready."])
        .env("BURIN_PIPELINE_DIR", common::bundled_pipelines_dir())
        .env("BURIN_PROVIDER_CATALOG", catalog)
        .env("BURIN_SKIP_KEYCHAIN", "1")
        .env("TERM_PROGRAM", "WezTerm")
        .env_remove("BURIN_NOTIFY_SILENT");
    if assistant {
        command.arg("--assistant");
    }
    if scenario == TurnCase::SpendLimit {
        command.args(["--max-spend-usd", "0.01"]);
    }
    if silent {
        command.env("BURIN_NOTIFY_SILENT", "1");
    }
    common::with_hermetic_burin_home(&mut command, &project);
    common::with_hermetic_harn_roots(&mut command, &project);
    common::with_hermetic_git_config_block(&mut command);
    lane.apply_isolation(&mut command);
    std::fs::write(common::hermetic_burin_home(&project).join("config.json"), json!({
        "notifications": {"enabled": enabled, "channels": {"desktop": true, "sound": false, "bell": false}, "onlyWhenUnfocused": false}
    }).to_string()).unwrap();
    let (mut master, slave) = stderr_terminal();
    let terminal = std::thread::spawn(move || {
        let mut result = Vec::new();
        let mut buffer = [0; 4096];
        loop {
            match master.read(&mut buffer) {
                Ok(0) => break,
                Ok(count) => result.extend_from_slice(&buffer[..count]),
                Err(error) if error.raw_os_error() == Some(libc::EIO) => break,
                Err(error) => panic!("read terminal: {error}"),
            }
        }
        String::from_utf8_lossy(&result).into_owned()
    });
    let child = command
        .stdout(Stdio::piped())
        .stderr(Stdio::from(slave))
        .spawn()
        .unwrap();
    drop(command);
    let output = child.wait_with_output().unwrap();
    let terminal = terminal.join().unwrap();
    let envelope: Value = serde_json::from_slice(&output.stdout).unwrap_or_else(|error| {
        panic!(
            "stdout remains one JSON envelope: {error}; status={}; stdout={:?}; terminal={terminal:?}",
            output.status,
            String::from_utf8_lossy(&output.stdout)
        )
    });
    if scenario == TurnCase::SpendLimit {
        assert_eq!(output.status.code(), Some(1), "{envelope}\n{terminal}");
        assert_eq!(envelope["completed"], false, "{envelope}");
        assert_eq!(envelope["terminal"]["kind"], "policy_budget", "{envelope}");
        assert!(
            envelope["budget_exhausted"]["cost_usd"].as_f64().unwrap() >= 0.01,
            "{envelope}"
        );
    } else {
        assert!(output.status.success(), "{envelope}\n{terminal}");
        assert_eq!(envelope["completed"], true, "{envelope}");
    }
    if scenario == TurnCase::Question {
        assert!(
            envelope["tool_call_events"]
                .as_array()
                .unwrap()
                .iter()
                .any(|call| call["tool_name"] == "ask_user"),
            "the actual question tool was never reached: {envelope}"
        );
    }
    (envelope, terminal)
}

#[test]
fn assistant_notifications_reach_the_terminal_and_preserve_all_opt_outs() {
    let (_, completed) = run_case(true, TurnCase::Ready, true, false);
    assert!(completed.contains("\u{1b}]"), "{completed:?}");
    assert!(
        completed.contains("notification-project: assistant session finished"),
        "{completed:?}"
    );
    let (_, question) = run_case(true, TurnCase::Question, true, false);
    assert!(
        question.contains("notification-project: a question for you: Which output format?"),
        "{question:?}"
    );
    for (assistant, enabled, silent) in [
        (true, false, false),
        (true, true, true),
        (false, true, false),
    ] {
        let (_, muted) = run_case(assistant, TurnCase::Ready, enabled, silent);
        assert!(
            !muted.contains("\u{1b}]"),
            "unexpected notification: {muted:?}"
        );
    }
    let (_, capped) = run_case(true, TurnCase::SpendLimit, true, false);
    assert!(
        capped.contains("notification-project: spend limit reached"),
        "{capped:?}"
    );
}
