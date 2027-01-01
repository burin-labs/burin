//! In a process of its own, because ending a session's programs reaches every
//! program this process started.
#![cfg(any(target_os = "macos", target_os = "linux"))]

use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::{Mutex, PoisonError};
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

/// Ending reaches the other test's programs too.
static ONE_AT_A_TIME: Mutex<()> = Mutex::new(());

fn written(path: &Path) -> i32 {
    let end = Instant::now() + Duration::from_secs(20);
    loop {
        let text = std::fs::read_to_string(path).unwrap_or_default();
        if let Ok(pid) = text.trim().parse() {
            return pid;
        }
        assert!(Instant::now() < end, "{} never started", path.display());
        std::thread::sleep(Duration::from_millis(10));
    }
}

fn runs(pid: i32) -> bool {
    // SAFETY: signal 0 only asks whether the program is there.
    unsafe { libc::kill(pid, 0) == 0 }
}

fn ends(pid: i32) -> bool {
    let end = Instant::now() + Duration::from_secs(5);
    while runs(pid) && Instant::now() < end {
        std::thread::sleep(Duration::from_millis(10));
    }
    !runs(pid)
}

fn git(directory: &Path) -> Command {
    let mut git = Command::new("git");
    git.current_dir(directory)
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .args(["-c", "user.name=T", "-c", "user.email=t@example.com"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    git
}

/// A command's Git that waits for a hook, and one that never finishes.
#[test]
fn git_cleans_up_before_it_ends() {
    let _one = ONE_AT_A_TIME.lock().unwrap_or_else(PoisonError::into_inner);
    let temp = tempfile::tempdir().unwrap();
    let at = |name: &str| temp.path().join(name);
    assert!(git(temp.path())
        .args(["init", "-q"])
        .status()
        .unwrap()
        .success());
    std::fs::write(at("file"), "text").unwrap();
    assert!(git(temp.path())
        .args(["add", "file"])
        .status()
        .unwrap()
        .success());
    let hook = at(".git/hooks/pre-commit");
    std::fs::create_dir_all(hook.parent().unwrap()).unwrap();
    std::fs::write(&hook, "#!/bin/sh\ntrap '' TERM\necho $$ > hook\nsleep 75\n").unwrap();
    std::fs::set_permissions(&hook, std::fs::Permissions::from_mode(0o755)).unwrap();
    follow();
    let mut command = Command::new("/bin/sh")
        .args([
            "-c",
            "mkfifo never; git cat-file --batch <> never & echo $! > reader
             git -c user.name=T -c user.email=t@example.com commit -qam x & wait",
        ])
        .current_dir(temp.path())
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .process_group(0)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let (hook, reader) = (written(&at("hook")), written(&at("reader")));
    let lock = at(".git/index.lock");
    assert!(lock.exists() && runs(reader), "the control must hold");

    let asked = Instant::now();
    end_all();

    assert!(
        asked.elapsed() < Duration::from_secs(4),
        "{:?}",
        asked.elapsed()
    );
    assert!(!command.wait().unwrap().success());
    assert!(ends(hook) && ends(reader));
    assert!(!lock.exists(), "Git removed its lock file");
}

/// Harn starts a tool server in Burin's own process group.
#[test]
fn a_tool_server_and_what_it_started_end() {
    let _one = ONE_AT_A_TIME.lock().unwrap_or_else(PoisonError::into_inner);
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
    let pid = |name: &str| written(&temp.path().join(name));
    let child = pid("child");
    let others = ["person", "other_session", "other_server"].map(pid);
    assert!(runs(child), "the control must hold");
    for pid in others {
        // SAFETY: both calls only read.
        let (group, own) = unsafe { (libc::getpgid(pid), libc::getpgrp()) };
        assert_eq!(group, own, "the control must hold");
    }

    end_all();

    assert!(!server.wait().unwrap().success());
    assert!(ends(child));
    assert!(others.into_iter().all(runs));
    assert!(browser.try_wait().unwrap().is_none());
    browser.kill().unwrap();
    browser.wait().unwrap();
    for pid in others {
        // SAFETY: programs this test started, checked just above.
        unsafe { libc::kill(pid, libc::SIGKILL) };
    }
}
