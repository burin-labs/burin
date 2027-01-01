//! In a process of its own, because ending a session's programs reaches every
//! program this process started.
#![cfg(any(target_os = "macos", target_os = "linux"))]

use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use burin_tui_util::started_programs::{end_all, follow, leave_alone};

fn shell(script: &str, directory: &Path) -> Child {
    Command::new("/bin/sh")
        .args(["-c", script])
        .current_dir(directory)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap()
}

/// Harn starts a tool server in Burin's own process group.
#[test]
fn a_tool_server_and_what_it_started_end() {
    let temp = tempfile::tempdir().unwrap();
    follow();
    let mut server = shell(
        "trap '' TERM HUP INT; sleep 70 & echo $! > child; wait; sleep 70",
        temp.path(),
    );
    let mut browser = shell("exec sleep 71", temp.path());
    leave_alone(browser.id());
    // What a person left running with `!`.
    let mut started_by_hand = shell("sleep 72 & echo $! > person", temp.path());
    started_by_hand.wait().unwrap();
    // Another session with its own tool server, in this process's group.
    let mut script = shell(
        "(sleep 73 & echo $! > other_server; wait) & echo $! > other_session",
        temp.path(),
    );
    script.wait().unwrap();
    let pid = |name: &str| -> i32 {
        let end = Instant::now() + Duration::from_secs(20);
        loop {
            let text = std::fs::read_to_string(temp.path().join(name)).unwrap_or_default();
            if let Ok(pid) = text.trim().parse() {
                return pid;
            }
            assert!(Instant::now() < end, "{name} never started");
            std::thread::sleep(Duration::from_millis(10));
        }
    };
    let child = pid("child");
    let others = ["person", "other_session", "other_server"].map(pid);
    // SAFETY: signal 0 only asks whether the program is there.
    let runs = |pid: i32| unsafe { libc::kill(pid, 0) } == 0;
    assert!(runs(child), "the control must hold");
    for pid in others {
        // SAFETY: both calls only read.
        let (group, own) = unsafe { (libc::getpgid(pid), libc::getpgrp()) };
        assert_eq!(group, own, "the control must hold");
    }

    end_all();

    assert!(!server.wait().unwrap().success());
    let end = Instant::now() + Duration::from_secs(5);
    while runs(child) && Instant::now() < end {
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(!runs(child));
    assert!(others.into_iter().all(runs));
    assert!(browser.try_wait().unwrap().is_none());
    browser.kill().unwrap();
    browser.wait().unwrap();
    for pid in others {
        // SAFETY: programs this test started, checked just above.
        unsafe { libc::kill(pid, libc::SIGKILL) };
    }
}
