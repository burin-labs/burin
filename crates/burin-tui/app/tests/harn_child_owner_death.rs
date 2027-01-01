//! A `harn` child that `burin` is waiting on dies when `burin` is killed
//! (bc#9402).
//!
//! Observed before the fix: TUI runs killed by their terminal left their
//! session-title `harn` children behind, reparented to init and blocked on a
//! keychain prompt, so the prompts never stopped. The stand-in here is a `harn`
//! that blocks forever. `burin` is SIGKILLed, so no destructor, signal handler
//! or cleanup hook of its own can run; only the kernel closing its end of the
//! guardian's liveness pipe can stop the child.
#![cfg(unix)]

mod common;

use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::Stdio;
use std::time::{Duration, Instant};

use common::with_hermetic_burin_home;

const BLOCKING_HARN: &str = r#"#!/bin/sh
if [ "$1" = "--version" ]; then echo "harn 0.0.0"; exit 0; fi
echo $$ > "$CHILD_PIDFILE"
exec sleep 600
"#;

fn alive(pid: i32) -> bool {
    unsafe { libc::kill(pid, 0) == 0 }
}

fn wait_for(deadline: Duration, mut done: impl FnMut() -> bool) -> bool {
    let start = Instant::now();
    while start.elapsed() < deadline {
        if done() {
            return true;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    done()
}

#[test]
fn a_harn_child_does_not_outlive_a_killed_burin() {
    let dir = tempfile::tempdir().expect("tempdir");
    let project = dir.path().join("project");
    std::fs::create_dir_all(&project).expect("project");
    let harn = dir.path().join("harn");
    std::fs::write(&harn, BLOCKING_HARN).expect("write blocking harn");
    std::fs::set_permissions(&harn, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    let pidfile = dir.path().join("child.pid");

    let mut command = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"));
    command
        .args(["headless", "persona", "list"])
        .current_dir(&project)
        .env("BURIN_HARN_BINARY", &harn)
        .env("CHILD_PIDFILE", &pidfile)
        .env("HARN_SECRET_PROVIDERS", "env")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    with_hermetic_burin_home(&mut command, &project);
    let mut burin = command.spawn().expect("spawn burin");

    let started = wait_for(Duration::from_secs(60), || {
        std::fs::read_to_string(&pidfile).is_ok_and(|text| !text.trim().is_empty())
    });
    if !started {
        let _ = burin.kill();
        panic!("the harn child never started, so this run proves nothing");
    }
    let child: i32 = read_pid(&pidfile);
    assert!(
        alive(child),
        "the harn child is running before burin is killed"
    );

    burin.kill().expect("SIGKILL burin");
    burin.wait().expect("reap burin");

    let gone = wait_for(Duration::from_secs(5), || !alive(child));
    if !gone {
        unsafe { libc::kill(child, libc::SIGKILL) };
    }
    assert!(gone, "harn child {child} outlived the killed burin");
}

fn read_pid(path: &Path) -> i32 {
    std::fs::read_to_string(path)
        .expect("read child pid")
        .trim()
        .parse()
        .expect("child pid is a number")
}
