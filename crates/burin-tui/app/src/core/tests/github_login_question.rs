use super::super::actions::{confirm_modal, dismiss_modal};
use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_render::ApprovalState;

/// The login question starts on "Not now", is asked once, and only "Allow"
/// restarts the runtime into a session that carries the grant.
#[test]
fn the_github_login_question_is_asked_once_and_saves_the_answer() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let env = EnvGuard::new(&["BURIN_TESTING", "BURIN_WORKSPACE_TRUST_PATH", "BURIN_HOME"]);
    env.set("BURIN_TESTING", "1");
    env.set("BURIN_WORKSPACE_TRUST_PATH", dir.path().join("trust.json"));
    env.set("BURIN_HOME", dir.path().join("home"));
    std::fs::create_dir_all(dir.path().join("home")).unwrap();
    let project_root = dir.path().to_string_lossy().into_owned();
    burin_tui_permissions::run_trust(
        &project_root,
        &burin_tui_permissions::ActionArgs {
            action: Some("grant".to_string()),
            ..Default::default()
        },
    )
    .unwrap();
    let (transport, _requests) = ChannelTransport::for_test();
    let load = burin_tui_util::github_cli_login::load;
    use burin_tui_util::github_cli_login::GithubCliLoginDecision::{Allowed, Declined};

    let mut app = App::new_with_project_root(project_root.clone());
    app.github_login_can_be_offered = true;
    app.offer_session_open_followups();
    let pending = app.approval.as_ref().expect("the login question");
    assert!(
        !pending
            .state
            .selected_option(&pending.request)
            .unwrap()
            .grants
    );
    confirm_modal(&mut app, &transport).expect("answer not now");
    assert_eq!(load(), Some(Declined));
    assert!(!app.restart_harn_requested);
    app.offer_session_open_followups();
    assert!(app.approval.is_none(), "asked twice in one session");

    let mut app = App::new_with_project_root(project_root);
    app.restart_harn_supported = true;
    app.github_login_can_be_offered = true;
    app.offer_session_open_followups();
    let pending = app.approval.as_mut().expect("the login question");
    pending.state = ApprovalState::with_selected(0);
    confirm_modal(&mut app, &transport).expect("answer allow");
    assert_eq!(load(), Some(Allowed));
    assert!(app.restart_harn_requested, "the grant needs a new engine");

    // Esc is no answer: it saves nothing and gives no login.
    std::fs::remove_file(dir.path().join("home/config.json")).unwrap();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.github_login_can_be_offered = true;
    app.offer_session_open_followups();
    assert!(app.approval.is_some(), "the login question");
    dismiss_modal(&mut app, &transport).expect("dismiss the question");
    assert!(app.approval.is_none());
    assert_eq!(load(), None);
}
