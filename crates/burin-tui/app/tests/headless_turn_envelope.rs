//! A terminal envelope cannot conceal signal termination (#9263).

#![cfg(unix)]

mod common;

use std::os::unix::process::ExitStatusExt;
use std::process::Command;

#[test]
#[should_panic(expected = "terminated by signal")]
fn valid_envelope_followed_by_signal_is_rejected() {
    let output = Command::new("/bin/sh")
        .args(["-c", "printf '%s\\n' '{\"completed\":true}'; kill -TERM $$"])
        .output()
        .expect("run signaled child");
    assert_eq!(
        output.status.signal(),
        Some(15),
        "child must die by SIGTERM"
    );
    let envelope: serde_json::Value = serde_json::from_slice(&output.stdout)
        .expect("the child must write valid JSON before termination");
    assert_eq!(envelope["completed"], true);
    common::headless_turn_envelope(&output, "the signaled headless turn");
}

#[test]
fn normal_nonzero_exit_preserves_denied_envelope() {
    let output = Command::new("/bin/sh")
        .args([
            "-c",
            "printf '%s\\n' '{\"completed\":false,\"stop_reason\":\"policy_blocked\"}'; exit 2",
        ])
        .output()
        .expect("run denied child");
    assert_eq!(output.status.code(), Some(2));
    assert_eq!(output.status.signal(), None);
    let envelope = common::headless_turn_envelope(&output, "the denied headless turn");
    assert_eq!(envelope["completed"], false);
    assert_eq!(envelope["stop_reason"], "policy_blocked");
}
