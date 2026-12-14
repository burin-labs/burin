//! `/approve`: the approval ladder, reachable and persistent.
//!
//! Split out of `slash_session.rs` when these tests pushed that file past the
//! Rust file-length cap. They share one subject — the rung a session runs in
//! and the one it starts in — so they read better together than appended to a
//! file that covers every other session command.

use super::super::app::App;
use super::run_command;
use burin_tui_engine::ChannelTransport;
use burin_tui_permissions::permission_policy::ApprovalMode;
use burin_tui_util::test_env::EnvGuard;

#[test]
fn slash_approve_sets_session_approval_rung() {
    // `/approve` writes the standing choice, so this test needs its own
    // `BURIN_HOME`. Without the guard it would edit the real user's
    // `~/.burin/config.json`.
    let _guard = EnvGuard::new(&["BURIN_HOME"]);
    let home = crate::core::tests::canonical_tempdir().expect("temp home");
    std::env::set_var("BURIN_HOME", home.path());

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    // A fresh session starts in the shared interactive default, not a literal
    // this test restates.
    assert_eq!(
        app.approval_rung,
        burin_tui_permissions::permission_policy::default_interactive_rung()
    );

    let notice = run_command(&mut app, &transport, "/approve auto-edit")
        .expect("auto-edit")
        .expect("notice");
    assert_eq!(app.approval_mode(), ApprovalMode::AutoEdit);
    assert!(notice.contains("auto-edit"));

    let notice = run_command(&mut app, &transport, "/approve prompt")
        .expect("prompt")
        .expect("notice");
    assert_eq!(app.approval_mode(), ApprovalMode::Prompt);
    assert!(notice.contains("prompt"));

    let notice = run_command(&mut app, &transport, "/approve prompt-writes")
        .expect("approve")
        .expect("notice");
    assert_eq!(app.approval_mode(), ApprovalMode::PromptWrites);
    assert!(notice.contains("prompt-writes"));

    let status = run_command(&mut app, &transport, "/approve")
        .expect("status")
        .expect("notice");
    assert!(status.contains("Approvals: prompt-writes"));

    let error = run_command(&mut app, &transport, "/approve sometimes").expect_err("invalid mode");
    assert!(error.contains("Unknown approval mode"));
    assert_eq!(app.approval_mode(), ApprovalMode::PromptWrites);
}

/// The two rungs bc#8752 filed: implemented, and unreachable from here.
///
/// Falsifier: restore `parse_approval_mode`'s four-entry table and this fails
/// three ways — `auto-review` is refused as unknown, `never` resolves to `auto`
/// with a person still answering, and neither publishes a resolver.
#[test]
fn slash_approve_reaches_the_reviewer_and_never_rungs_and_publishes_the_resolver() {
    use burin_tui_permissions::permission_policy::ApprovalResolver;

    let _guard = EnvGuard::new(&["BURIN_HOME"]);
    let home = crate::core::tests::canonical_tempdir().expect("temp home");
    std::env::set_var("BURIN_HOME", home.path());

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    // The default is the reviewer (bc#11259). Move to a person first, so a
    // resolver read after each switch below is a real change and not a value
    // that was already set.
    assert_eq!(
        app.host_session_controls.approval_resolver(),
        ApprovalResolver::AutoReview
    );
    run_command(&mut app, &transport, "/approve auto-edit --session").expect("auto-edit");
    assert_eq!(
        app.host_session_controls.approval_resolver(),
        ApprovalResolver::Host
    );

    let notice = run_command(&mut app, &transport, "/approve auto-review")
        .expect("auto-review is a rung")
        .expect("notice");
    assert_eq!(app.approval_rung.name, "auto-review");
    // The load-bearing pair. `auto-review` differs from `auto-edit` in the
    // resolver ALONE, so a mode-only publish would leave this `Host` while
    // reporting that the rung changed.
    assert_eq!(app.approval_mode(), ApprovalMode::AutoEdit);
    assert_eq!(
        app.host_session_controls.approval_resolver(),
        ApprovalResolver::AutoReview
    );
    assert!(notice.contains("reviewer model"), "{notice}");

    let notice = run_command(&mut app, &transport, "/approve yolo")
        .expect("yolo is a spelling of never")
        .expect("notice");
    // Before this change `yolo` landed on `auto`, the neighbouring rung, whose
    // resolver is still a person.
    assert_eq!(app.approval_rung.name, "never");
    assert_eq!(
        app.host_session_controls.approval_resolver(),
        ApprovalResolver::AllowAll
    );
    assert!(notice.contains("never"), "{notice}");
}

/// A rung chosen once is the rung the next session starts in.
///
/// Falsifier: drop the `set_standing_approval_rung` call from
/// `set_tool_approval` and the reload below reads the default.
#[test]
fn slash_approve_saves_the_standing_rung_and_session_scope_does_not() {
    use burin_tui_permissions::permission_policy::standing_approval_rung;
    use burin_tui_util::session_config;

    let _guard = EnvGuard::new(&["BURIN_HOME"]);
    let home = crate::core::tests::canonical_tempdir().expect("temp home");
    std::env::set_var("BURIN_HOME", home.path());

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();

    // Nothing configured yet: a known non-default read has to be produced
    // before a later read of the same path proves anything.
    let before = standing_approval_rung(session_config::load().standing_approval_rung_text()).0;
    assert_eq!(before.name, "auto-review");

    run_command(&mut app, &transport, "/approve never").expect("never");
    let saved = standing_approval_rung(session_config::load().standing_approval_rung_text()).0;
    assert_eq!(saved.name, "never", "the choice must survive the session");

    // `--session` changes the live rung and leaves the saved one alone.
    let notice = run_command(&mut app, &transport, "/approve prompt --session")
        .expect("session scope")
        .expect("notice");
    assert!(notice.contains("This session only"), "{notice}");
    assert_eq!(app.approval_rung.name, "prompt");
    let still = standing_approval_rung(session_config::load().standing_approval_rung_text()).0;
    assert_eq!(still.name, "never", "--session must not write the file");
}

/// The hint that makes the standing rungs discoverable (bc#8752).
#[test]
fn repeated_approvals_earn_one_standing_choice_hint() {
    let mut app = App::new();
    // The hint is for a person answering every ask by hand; under the default
    // reviewer they see only what it would not approve.
    assert_eq!(app.note_approval_answered(), None);
    app.approvals_answered = 0;
    app.set_approval_rung(
        burin_tui_permissions::permission_policy::approval_rung("auto-edit").expect("auto-edit"),
    );
    // Below the threshold nothing is said: a hint on the first approval is
    // noise, and the report was about accumulated ones.
    for _ in 0..4 {
        assert_eq!(app.note_approval_answered(), None);
    }
    let hint = app
        .note_approval_answered()
        .expect("the fifth earns a hint");
    assert!(hint.contains("/approve"), "{hint}");
    assert!(hint.contains("auto-review"), "{hint}");
    assert!(hint.contains("never"), "{hint}");
    // Once, not every approval from here on.
    for _ in 0..5 {
        assert_eq!(app.note_approval_answered(), None);
    }
}
