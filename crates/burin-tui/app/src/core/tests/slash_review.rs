//! `/review apply` contracts for staged and live filesystem modes.

use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_state::Overlay;
use serde_json::json;

#[test]
fn slash_review_apply_staged_writes_partial_accepts_after_discarding_overlay() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let src = dir.path().join("src");
    std::fs::create_dir_all(&src).unwrap();
    std::fs::write(src.join("lib.rs"), "a\ncontext\nx\n").unwrap();
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".into());
    app.fs_apply_mode = FsApplyMode::Staged;
    stage_review_diff(&mut app, "edit-1", "src/lib.rs");
    app.overlay_data.review.store.toggle_hunk("src/lib.rs", 1);

    let notice = run_command(&mut app, &transport, "/review apply")
        .expect("review apply")
        .expect("notice");
    assert!(notice.contains("staged mode"));
    assert_eq!(
        std::fs::read_to_string(src.join("lib.rs")).unwrap(),
        "b\ncontext\nx\n"
    );
    assert_eq!(app.overlay_data.review.staged_file_count(), 0);
    assert_eq!(app.ui.overlay(), Overlay::None);

    let frame = req_rx.try_recv().expect("discard request");
    assert_eq!(frame["method"], json!("session/fs_discard_staged"));
    assert_eq!(frame["params"]["sessionId"], json!("sess-1"));
    assert_eq!(frame["params"]["paths"], json!(["src/lib.rs"]));
    assert!(
        req_rx.try_recv().is_err(),
        "partial staged file is not committed wholesale"
    );
}

#[test]
fn slash_review_apply_live_restores_full_files_and_reverts_partial_hunks() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let src = dir.path().join("src");
    std::fs::create_dir_all(&src).unwrap();
    std::fs::write(src.join("full.rs"), "b\ncontext\ny\n").unwrap();
    std::fs::write(src.join("partial.rs"), "b\ncontext\ny\n").unwrap();
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".into());
    stage_review_diff(&mut app, "edit-full", "src/full.rs");
    stage_review_diff(&mut app, "edit-partial", "src/partial.rs");
    app.overlay_data.review.store.discard_file("src/full.rs");
    app.overlay_data
        .review
        .store
        .toggle_hunk("src/partial.rs", 1);

    let notice = run_command(&mut app, &transport, "/review apply --mode live")
        .expect("review apply")
        .expect("notice");
    assert!(notice.contains("live mode"));
    assert_eq!(
        std::fs::read_to_string(src.join("partial.rs")).unwrap(),
        "b\ncontext\nx\n"
    );
    assert_eq!(app.overlay_data.review.staged_file_count(), 1);

    let frame = req_rx.try_recv().expect("restore request");
    let request_id = frame["id"].as_u64().expect("restore request id");
    assert_eq!(frame["method"], json!("session/restore_tool_call"));
    assert_eq!(frame["params"]["sessionId"], json!("sess-1"));
    assert_eq!(frame["params"]["toolCallId"], json!("edit-full"));
    assert_eq!(frame["params"]["paths"], json!(["src/full.rs"]));
    assert!(app.pending_command_responses.contains_key(&request_id));
    assert!(app.handle_command_response(
        &json!(request_id),
        &json!({
            "toolCallId": "edit-full",
            "restoredPaths": ["src/full.rs"],
            "skippedPathsWithReasons": [],
        }),
    ));
    assert_eq!(
        app.notice_text(),
        Some("Restored 1 path(s) for tool call edit-full; 0 path(s) skipped.")
    );
    assert_eq!(app.overlay_data.review.staged_file_count(), 0);
    assert!(req_rx.try_recv().is_err());
}

#[test]
fn slash_review_apply_rejects_paths_outside_workspace_before_acp_request() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".into());
    app.fs_apply_mode = FsApplyMode::Staged;
    stage_review_diff(&mut app, "edit-escape", "../escape.rs");

    let error = run_command(&mut app, &transport, "/review apply").expect_err("unsafe path");
    assert!(error.contains("must stay inside the workspace"));
    assert!(
        req_rx.try_recv().is_err(),
        "unsafe review path must not send ACP requests"
    );
    assert_eq!(app.overlay_data.review.staged_file_count(), 1);
}
