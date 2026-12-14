//! Smoke tests for Burin's re-export of the Harn-owned terminal engine.

#![cfg(unix)]

use std::collections::BTreeMap;
use std::time::Duration;

use burin_tui_testkit::{
    InputEvent, KeyCode, NamedKey, ProcessStatus, SessionOptions, TerminalError, TerminalSession,
};

const SMOKE_TIMEOUT: Duration = Duration::from_secs(3);

#[test]
fn drives_a_shell_through_a_typed_terminal() {
    let script = "stty -echo; printf 'PTY_READY'; read line; printf 'GOT:%s' \"$line\"; cat";
    let Some(session) = spawn_shell_or_skip(script) else {
        return;
    };

    session
        .wait_idle(Duration::from_millis(20), SMOKE_TIMEOUT)
        .expect("child should paint its ready marker");
    let before = session.capture(None).expect("capture before input");
    assert!(before.text_rows.join("\n").contains("PTY_READY"));

    session
        .send(&[
            InputEvent::Text {
                text: "hello".into(),
            },
            InputEvent::Key {
                key: KeyCode::Named {
                    name: NamedKey::Enter,
                },
                modifiers: vec![],
            },
        ])
        .expect("send input line");
    session
        .wait_idle_after(before.revision, Duration::from_millis(20), SMOKE_TIMEOUT)
        .expect("input-driven output should settle after a newer revision");
    assert!(session
        .capture(None)
        .expect("capture after input")
        .text_rows
        .join("\n")
        .contains("GOT:hello"));

    let status = session.end(SMOKE_TIMEOUT).expect("end child");
    assert!(status.finished());
}

#[test]
fn reports_a_nonzero_exit_code() {
    let Some(session) = spawn_shell_or_skip("exit 3") else {
        return;
    };

    let status = session.wait_exit(SMOKE_TIMEOUT).expect("child should exit");
    assert!(matches!(
        status,
        ProcessStatus::Exited { code: Some(3), .. }
    ));
}

fn spawn_shell_or_skip(script: &str) -> Option<TerminalSession> {
    match TerminalSession::spawn(SessionOptions {
        argv: vec!["sh".into(), "-c".into(), script.into()],
        rows: 24,
        cols: 80,
        cwd: None,
        env: BTreeMap::new(),
        env_remove: Vec::new(),
        raw_capacity: 4096,
    }) {
        Ok(session) => Some(session),
        Err(TerminalError::OpenPty(error)) => {
            eprintln!("skipping PTY smoke test (no PTY available): {error}");
            None
        }
        Err(error) => panic!("failed to spawn shell in PTY: {error}"),
    }
}
