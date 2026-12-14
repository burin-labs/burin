use super::*;
use burin_tui_engine::{decode_frame, ChannelTransport};
use burin_tui_input::{ChordResolver, KeyMap};
use burin_tui_state::Overlay;

#[test]
fn failed_live_review_restore_preserves_the_diff_and_keyboard_marks() {
    let (_dir, mut app, transport, request, _requests) = begin_restore(&["README.md"]);
    assert_eq!(
        app.overlay_data.review.staged_file_count(),
        1,
        "a request is not a restore"
    );
    deliver(
        &mut app,
        json!({"jsonrpc":"2.0", "id":request["id"], "error":{"code":-32603,"message":"no snapshots registered"}}),
    );
    assert_eq!(app.overlay_data.review.staged_file_count(), 1);
    assert!(app
        .overlay_data
        .review
        .store
        .file("README.md")
        .unwrap()
        .is_fully_discarded());
    assert_eq!(
        app.notice_text(),
        Some("Could not restore the reviewed files. Open /doctor for details.")
    );
    let diagnostics = run_command(&mut app, &transport, "/doctor")
        .unwrap()
        .unwrap();
    assert!(diagnostics.contains("no snapshots registered"));
    assert!(diagnostics.contains("edit-batch in conversation review-session"));
    run_command(&mut app, &transport, "/review").unwrap();
    assert_eq!(app.ui.overlay(), Overlay::Review);
    for (width, height) in [(80, 24), (120, 36)] {
        let mut terminal =
            ratatui::Terminal::new(ratatui::backend::TestBackend::new(width, height)).unwrap();
        terminal
            .draw(|frame| {
                let _ = crate::view::draw(
                    frame,
                    &app.view(),
                    &burin_tui_render::RenderConfig::default(),
                );
            })
            .unwrap();
        let screen = terminal.backend().to_string();
        assert!(screen.contains("README.md"), "{screen}");
        assert!(screen.contains("+2|-2"), "{screen}");
        assert!(screen.contains("@@ -3,1 +3,1 @@"), "{screen}");
        assert!(screen.contains("-x"), "{screen}");
        assert!(screen.contains("+y"), "{screen}");
    }
}

#[test]
fn live_review_restore_removes_only_confirmed_requested_paths() {
    let (_dir, mut app, transport, request, _requests) = begin_restore(&["README.md", "notes.md"]);
    deliver(
        &mut app,
        json!({"jsonrpc":"2.0", "id":request["id"], "result":{
            "toolCallId":"edit-batch", "restoredPaths":["README.md"],
            "skippedPathsWithReasons":[{"path":"notes.md", "reason":"file changed"}]
        }}),
    );
    assert_eq!(
        app.overlay_data.review.staged_paths().collect::<Vec<_>>(),
        ["notes.md"]
    );
    assert!(app
        .overlay_data
        .review
        .store
        .file("notes.md")
        .unwrap()
        .is_fully_discarded());
    assert!(app.notice_text().unwrap().contains("1 path(s) skipped"));
    run_command(&mut app, &transport, "/review").unwrap();
    assert_eq!(app.ui.overlay(), Overlay::Review);
}

#[test]
fn invalid_or_empty_live_restore_receipts_leave_review_available() {
    for result in [
        json!({}),
        json!({"toolCallId":"foreign", "restoredPaths":["README.md"]}),
        json!({"toolCallId":"edit-batch", "restoredPaths":[]}),
        json!({"toolCallId":"edit-batch", "restoredPaths":["README.md"], "skippedPathsWithReasons":[{"path":"README.md", "reason":"not restored"}]}),
    ] {
        let (_dir, mut app, _transport, request, _requests) = begin_restore(&["README.md"]);
        deliver(
            &mut app,
            json!({"jsonrpc":"2.0", "id":request["id"], "result":result}),
        );
        assert_eq!(app.overlay_data.review.staged_file_count(), 1);
    }
}

#[test]
fn old_live_restore_receipts_cannot_clear_another_review() {
    for different_session in [false, true] {
        let (_dir, mut app, _transport, request, _requests) = begin_restore(&["README.md"]);
        app.overlay_data.review.clear_turn();
        if different_session {
            app.session_id = Some("another-session".into());
        }
        stage_review_diff(
            &mut app,
            if different_session {
                "edit-batch"
            } else {
                "new-edit"
            },
            "README.md",
        );
        deliver(
            &mut app,
            json!({"jsonrpc":"2.0", "id":request["id"], "result":{
                "toolCallId":"edit-batch", "restoredPaths":["README.md"], "skippedPathsWithReasons":[]
            }}),
        );
        assert_eq!(app.overlay_data.review.staged_file_count(), 1);
    }
}

fn deliver(app: &mut App, frame: serde_json::Value) {
    apply_render_event(app, &decode_frame(&frame.to_string()));
}

#[test]
fn live_review_waits_for_a_receipt_before_retrying() {
    let (_dir, mut app, transport, request, mut requests) = begin_restore(&["README.md"]);
    let notice = run_command(&mut app, &transport, "/review apply")
        .unwrap()
        .unwrap();
    assert!(notice.contains("still being restored"));
    assert!(
        requests.try_recv().is_err(),
        "no second restore while the first is pending"
    );
    deliver(
        &mut app,
        json!({"jsonrpc":"2.0", "id":request["id"], "error":{"code":-32603, "message":"no snapshots registered"}}),
    );
    run_command(&mut app, &transport, "/review apply").unwrap();
    let retry = requests.try_recv().expect("failed restore can be retried");
    assert_eq!(retry["method"], "session/restore_tool_call");
    assert_ne!(retry["id"], request["id"]);
}

#[test]
fn old_live_restore_receipt_preserves_a_new_running_edit_candidate() {
    let (_dir, mut app, _transport, request, _requests) = begin_restore(&["README.md"]);
    app.overlay_data.review.clear_turn();
    deliver(
        &mut app,
        json!({"jsonrpc":"2.0", "method":"session/update", "params":{
            "sessionId":"review-session", "update": {
                "sessionUpdate":"tool_call_update", "toolCallId":"new-edit", "title":"edit", "status":"pending",
                "rawInput":{"path":"README.md", "unified_diff":"@@ -1,1 +1,1 @@\n-old\n+new"}
            }
        }}),
    );
    deliver(
        &mut app,
        json!({"jsonrpc":"2.0", "id":request["id"], "result":{
            "toolCallId":"edit-batch", "restoredPaths":["README.md"], "skippedPathsWithReasons":[]
        }}),
    );
    deliver(
        &mut app,
        json!({"jsonrpc":"2.0", "method":"session/update", "params":{
            "sessionId":"review-session", "update": {
                "sessionUpdate":"tool_call_update", "toolCallId":"new-edit", "title":"edit", "status":"completed"
            }
        }}),
    );
    assert_eq!(app.overlay_data.review.staged_file_count(), 1);
}

fn begin_restore(
    paths: &[&str],
) -> (
    tempfile::TempDir,
    App,
    ChannelTransport,
    serde_json::Value,
    tokio::sync::mpsc::UnboundedReceiver<serde_json::Value>,
) {
    let dir = canonical_tempdir().unwrap();
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("review-session".into());
    for path in paths {
        std::fs::write(dir.path().join(path), "b\ncontext\ny\n").unwrap();
        stage_review_diff(&mut app, "edit-batch", path);
    }
    run_command(&mut app, &transport, "/review").unwrap();
    let keymap = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&keymap);
    for _ in paths {
        for code in [
            KeyCode::Char(' '),
            KeyCode::Down,
            KeyCode::Char(' '),
            KeyCode::Right,
        ] {
            let action = resolve_key(&app, &mut resolver, press(code));
            apply_action(&mut app, &transport, action).unwrap();
        }
    }
    let action = resolve_key(&app, &mut resolver, press(KeyCode::Enter));
    apply_action(&mut app, &transport, action).unwrap();
    let request = requests.try_recv().expect("actual restore request");
    assert_eq!(request["method"], "session/restore_tool_call");
    assert_eq!(request["params"]["paths"], json!(paths));
    (dir, app, transport, request, requests)
}
