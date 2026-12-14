//! `!` composer shell passthrough (#2222): dispatch, output capture into the
//! transcript + a composer paste chip, truncation, the bare-`!` no-op, and
//! the explicit-deny permission gate.

use super::super::actions::submit_prompt_without_checkpoint as submit_prompt;
use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_state::MessageRole;
use serde_json::json;

fn type_line(app: &mut App, line: &str) {
    for ch in line.chars() {
        app.composer.insert_char(ch);
    }
}

fn system_messages(app: &App) -> Vec<String> {
    app.timeline
        .messages()
        .filter(|message| message.role == MessageRole::System)
        .map(|message| message.text.clone())
        .collect()
}

#[cfg(unix)]
#[test]
fn bang_line_runs_shell_and_never_becomes_a_prompt_turn() {
    // Hold the env lock + clear policy overrides so the deny test (which
    // mutates BURIN_PERMISSION_POLICY_USER_PATH under the same lock) cannot
    // race this test into a deny.
    let _env = EnvGuard::new(&[
        "BURIN_TESTING",
        "BURIN_PERMISSION_POLICY_USER_PATH",
        "BURIN_WORKSPACE_TRUST_PATH",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".into());

    type_line(&mut app, "!echo hello-from-bang");
    submit_prompt(&mut app, &transport).expect("submit");

    // No prompt turn launched, nothing on the wire.
    assert!(!app.is_turn_active());
    assert!(req_rx.try_recv().is_err(), "no session/prompt was sent");

    // The transcript got a local note with the command, exit code, and output.
    let notes = system_messages(&app);
    let note = notes.first().expect("a shell-output transcript note");
    assert!(note.contains("! echo hello-from-bang"), "{note}");
    assert!(note.contains("(exit 0)"), "{note}");
    assert!(note.contains("hello-from-bang"), "{note}");

    // The full output was coalesced into a composer paste chip.
    let chip = app.composer.pastes().last().expect("a paste chip");
    assert!(
        chip.full_text.contains("hello-from-bang"),
        "{}",
        chip.full_text
    );
    assert!(chip.full_text.contains("(exit 0)"), "{}", chip.full_text);
    // The buffer holds only the compact label (plus the separator space the
    // bang action appends so the user can keep typing), not the payload.
    assert_eq!(app.composer.text(), format!("{} ", chip.label()));
}

#[cfg(unix)]
#[test]
fn bang_runs_in_the_project_root() {
    // Hold the env lock + clear policy overrides so the deny test (which
    // mutates BURIN_PERMISSION_POLICY_USER_PATH under the same lock) cannot
    // race this test into a deny.
    let _env = EnvGuard::new(&[
        "BURIN_TESTING",
        "BURIN_PERMISSION_POLICY_USER_PATH",
        "BURIN_WORKSPACE_TRUST_PATH",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    std::fs::write(dir.path().join("marker.txt"), "present").unwrap();
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());

    type_line(&mut app, "!cat marker.txt");
    submit_prompt(&mut app, &transport).expect("submit");

    let chip = app.composer.pastes().last().expect("a paste chip");
    assert!(chip.full_text.contains("present"), "{}", chip.full_text);
}

#[cfg(unix)]
#[test]
fn bang_output_chip_ships_with_the_following_prompt() {
    // Hold the env lock + clear policy overrides so the deny test (which
    // mutates BURIN_PERMISSION_POLICY_USER_PATH under the same lock) cannot
    // race this test into a deny.
    let _env = EnvGuard::new(&[
        "BURIN_TESTING",
        "BURIN_PERMISSION_POLICY_USER_PATH",
        "BURIN_WORKSPACE_TRUST_PATH",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".into());

    type_line(&mut app, "!echo grounding-fact");
    submit_prompt(&mut app, &transport).expect("run bang");
    assert!(req_rx.try_recv().is_err());

    type_line(&mut app, "explain this output");
    submit_prompt(&mut app, &transport).expect("submit prompt");

    let frame = req_rx.try_recv().expect("a session/prompt request");
    assert_eq!(frame["method"], json!("session/prompt"));
    let blocks = frame["params"]["prompt"].as_array().expect("blocks");
    let resource = blocks
        .iter()
        .find(|block| block["type"] == json!("resource"))
        .expect("the paste chip rode along as a resource block");
    let text = resource["resource"]["text"].as_str().unwrap_or_default();
    assert!(text.contains("grounding-fact"), "{text}");
    assert!(text.contains("$ echo grounding-fact"), "{text}");
}

#[cfg(unix)]
#[test]
fn bang_redacts_secret_output_before_transcript_and_next_prompt() {
    let _env = EnvGuard::new(&[
        "BURIN_TESTING",
        "BURIN_PERMISSION_POLICY_USER_PATH",
        "BURIN_WORKSPACE_TRUST_PATH",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".into());

    let api_key = "sk-test-secret-123456";
    let bearer = "bearer-token-123456";
    type_line(
        &mut app,
        &format!(
            "!printf 'OPENAI_API_KEY={api_key}\\nAuthorization: Bearer {bearer}\\nsafe=value\\n'"
        ),
    );
    submit_prompt(&mut app, &transport).expect("run bang");

    let notes = system_messages(&app);
    let note = notes.first().expect("a shell-output transcript note");
    assert!(note.contains("OPENAI_API_KEY=[redacted]"), "{note}");
    assert!(note.contains("Authorization: Bearer [redacted]"), "{note}");
    assert!(note.contains("safe=value"), "{note}");
    assert!(!note.contains(api_key), "{note}");
    assert!(!note.contains(bearer), "{note}");

    let chip = app.composer.pastes().last().expect("a paste chip");
    assert!(chip.full_text.contains("OPENAI_API_KEY=[redacted]"));
    assert!(chip.full_text.contains("Authorization: Bearer [redacted]"));
    assert!(chip.full_text.contains("safe=value"));
    assert!(!chip.full_text.contains(api_key), "{}", chip.full_text);
    assert!(!chip.full_text.contains(bearer), "{}", chip.full_text);

    type_line(&mut app, "summarize this output");
    submit_prompt(&mut app, &transport).expect("submit prompt");
    let frame = req_rx.try_recv().expect("a session/prompt request");
    let blocks = frame["params"]["prompt"].as_array().expect("blocks");
    let resource = blocks
        .iter()
        .find(|block| block["type"] == json!("resource"))
        .expect("the paste chip rode along as a resource block");
    let text = resource["resource"]["text"].as_str().unwrap_or_default();
    assert!(text.contains("OPENAI_API_KEY=[redacted]"), "{text}");
    assert!(text.contains("Authorization: Bearer [redacted]"), "{text}");
    assert!(!text.contains(api_key), "{text}");
    assert!(!text.contains(bearer), "{text}");
}

#[cfg(unix)]
#[test]
fn bang_captures_stderr_and_nonzero_exit() {
    // Hold the env lock + clear policy overrides so the deny test (which
    // mutates BURIN_PERMISSION_POLICY_USER_PATH under the same lock) cannot
    // race this test into a deny.
    let _env = EnvGuard::new(&[
        "BURIN_TESTING",
        "BURIN_PERMISSION_POLICY_USER_PATH",
        "BURIN_WORKSPACE_TRUST_PATH",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());

    type_line(&mut app, "!echo oops >&2; exit 3");
    submit_prompt(&mut app, &transport).expect("submit");

    let notes = system_messages(&app);
    let note = notes.first().expect("a shell-output transcript note");
    assert!(note.contains("(exit 3)"), "{note}");
    assert!(note.contains("oops"), "{note}");
}

#[cfg(unix)]
#[test]
fn bang_long_output_is_truncated_in_the_note_but_full_in_the_chip() {
    // Hold the env lock + clear policy overrides so the deny test (which
    // mutates BURIN_PERMISSION_POLICY_USER_PATH under the same lock) cannot
    // race this test into a deny.
    let _env = EnvGuard::new(&[
        "BURIN_TESTING",
        "BURIN_PERMISSION_POLICY_USER_PATH",
        "BURIN_WORKSPACE_TRUST_PATH",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());

    // 200 lines: well past the 40-line /show-paste preview bound.
    type_line(
        &mut app,
        "!i=1; while [ $i -le 200 ]; do echo line-$i; i=$((i+1)); done",
    );
    submit_prompt(&mut app, &transport).expect("submit");

    let notes = system_messages(&app);
    let note = notes.first().expect("a shell-output transcript note");
    assert!(note.contains("output truncated"), "{note}");
    assert!(!note.contains("line-200"), "preview is bounded: {note}");

    let chip = app.composer.pastes().last().expect("a paste chip");
    assert!(
        chip.full_text.contains("line-200"),
        "chip keeps full output"
    );
}

#[test]
fn bare_bang_is_a_no_op() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());

    type_line(&mut app, "!");
    submit_prompt(&mut app, &transport).expect("submit");

    assert_eq!(app.composer.text(), "!", "composer keeps its text");
    assert_eq!(app.timeline.message_count(), 0);
    assert!(app.composer.pastes().is_empty());
    assert!(!app.is_turn_active());
    assert!(req_rx.try_recv().is_err());

    // Whitespace after `!` is still bare.
    app.composer.clear();
    type_line(&mut app, "!   ");
    submit_prompt(&mut app, &transport).expect("submit");
    assert_eq!(app.timeline.message_count(), 0);
    assert!(req_rx.try_recv().is_err());
}

#[cfg(unix)]
#[test]
fn explicit_deny_rule_blocks_bang_execution() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let _env = EnvGuard::new(&[
        "BURIN_TESTING",
        "BURIN_PERMISSION_POLICY_USER_PATH",
        "BURIN_WORKSPACE_TRUST_PATH",
    ]);
    std::env::set_var("BURIN_TESTING", "1");
    let policy_path = dir.path().join("user-permission-policy.json");
    std::fs::write(
        &policy_path,
        serde_json::to_string(&json!({
            "rules": [{
                "id": "deny-local-exec",
                "action": "deny",
                "match": { "tool": "run" },
                "reason": "local process execution is denied by policy"
            }]
        }))
        .unwrap(),
    )
    .unwrap();
    std::env::set_var("BURIN_PERMISSION_POLICY_USER_PATH", &policy_path);
    std::env::set_var(
        "BURIN_WORKSPACE_TRUST_PATH",
        dir.path().join("workspace-trust.json"),
    );

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_host_config(
        dir.path().to_string_lossy().into_owned(),
        AppHostConfig::resolve_from_host(),
    );
    app.session_id = Some("sess-1".into());

    type_line(&mut app, "!echo should-not-run");
    submit_prompt(&mut app, &transport).expect("submit");

    let notice = app.notice_text().expect("a blocked notice");
    assert!(notice.contains("blocked by permission policy"), "{notice}");
    assert!(
        system_messages(&app).is_empty(),
        "denied command produced no output note"
    );
    assert!(
        app.composer.pastes().is_empty(),
        "no chip for denied command"
    );
    assert!(req_rx.try_recv().is_err());
}

#[cfg(unix)]
#[test]
fn bang_blocks_recursive_force_delete_of_project_contents() {
    let _env = EnvGuard::new(&[
        "BURIN_TESTING",
        "BURIN_PERMISSION_POLICY_USER_PATH",
        "BURIN_WORKSPACE_TRUST_PATH",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let marker = dir.path().join("marker.txt");
    std::fs::write(&marker, "must survive").unwrap();
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".into());

    type_line(&mut app, "!rm -rf ./*");
    submit_prompt(&mut app, &transport).expect("submit");

    assert!(
        marker.exists(),
        "the bang passthrough must not wipe project contents"
    );
    let notice = app.notice_text().expect("a blocked notice");
    assert!(notice.contains("blocked"), "{notice}");
    assert!(system_messages(&app).is_empty());
    assert!(app.composer.pastes().is_empty());
    assert!(req_rx.try_recv().is_err());
}
