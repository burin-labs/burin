use super::*;
use burin_tui_util::test_env::EnvGuard;
use serde_json::json;

#[test]
fn restarting_an_empty_first_run_session_does_not_claim_history_was_restored() {
    let base = std::fs::canonicalize(std::env::temp_dir()).unwrap();
    let root = tempfile::Builder::new().tempdir_in(base).unwrap();
    let env = EnvGuard::new(&["BURIN_HOME", "BURIN_WORKSPACE_TRUST_PATH", "HARN_STATE_DIR"]);
    env.set("BURIN_HOME", root.path().join("home"));
    env.set("BURIN_WORKSPACE_TRUST_PATH", root.path().join("trust.json"));
    env.set("HARN_STATE_DIR", root.path().join("state"));
    let mut app = App::new_with_project_root(root.path().to_string_lossy().into_owned());
    apply_session_startup(
        &mut app,
        SessionStartup {
            github_login_can_be_offered: false,
            session_id: "empty-session".into(),
            load_session_supported: true,
            image_input_supported: false,
            restore_result: Some(json!({"sessionId": "empty-session"})),
            replay_events: vec![],
            active_prompt: false,
            parent_session_id: None,
        },
        false,
    );
    assert!(app.pending_session_recap_restore.is_some());
    let (transport, mut requests) = ChannelTransport::for_test();
    app.request_queued_session_recap_query(&transport).unwrap();
    let request = requests.try_recv().expect("actual recap request");
    assert_eq!(request["method"], "harn.session_recap.query");
    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: request["id"].clone(),
            result: json!({"state": "available", "snapshot": {
                "schemaVersion": 1, "sessionId": "empty-session",
                "query": {"sessionId": "empty-session", "runId": null,
                    "turnId": null, "fromEventId": null, "limit": null},
                "cursor": {"lastEventId": 0, "nextEventId": null},
                "coverage": {"scanned": 0, "matched": 0, "pending": 0,
                    "unassigned": 0, "truncated": false},
                "source": {"firstEventId": null, "lastEventId": null, "events": []},
                "contentHash": "sha256:empty", "projectionHash": "sha256:empty",
                "turns": [], "extensions": {}
            }}),
        },
    );
    assert!(app.pending_session_recap_restore.is_none());
    assert_eq!(app.session_id.as_deref(), Some("empty-session"));
    assert!(app.ui.notice().is_none());
    assert!(app.timeline.messages().next().is_none());
}
