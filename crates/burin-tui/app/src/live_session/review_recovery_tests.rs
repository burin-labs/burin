use super::*;
use burin_tui_app::core::{apply_action, resolve_key};
use burin_tui_engine::decode_frame;
use burin_tui_input::{ChordResolver, KeyMap};
use burin_tui_state::Overlay;
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use serde_json::json;

#[test]
fn a_reconnected_runtime_can_retry_an_unconfirmed_review_restore() {
    let base = std::fs::canonicalize(std::env::temp_dir()).unwrap();
    let root = tempfile::tempdir_in(base).unwrap();
    std::fs::write(root.path().join("README.md"), "new\n").unwrap();
    let mut app = App::new_with_project_root(root.path().to_string_lossy().into_owned());
    app.session_id = Some("review-session".into());
    let (transport, mut requests) = ChannelTransport::for_test();
    for event in replayed_edit() {
        apply_render_event(&mut app, &event);
    }
    request_restore(&mut app, &transport);
    let first = requests
        .try_recv()
        .expect("first restore reached the old connection");
    assert_eq!(first["method"], "session/restore_tool_call");
    assert_eq!(app.pending_command_responses.len(), 1);
    drop(transport);
    drop(requests);

    apply_session_startup(
        &mut app,
        SessionStartup {
            github_login_can_be_offered: false,
            session_id: "review-session".into(),
            load_session_supported: true,
            image_input_supported: false,
            restore_result: None,
            replay_events: replayed_edit(),
            active_prompt: false,
            parent_session_id: None,
        },
        false,
    );
    assert_eq!(
        app.pending_command_responses.len(),
        0,
        "old runtime requests must be retired"
    );
    assert_eq!(app.overlay_data.review.staged_file_count(), 1);
    let (transport, mut requests) = ChannelTransport::for_test();
    request_restore(&mut app, &transport);
    let retry = requests
        .try_recv()
        .expect("new connection can retry the review");
    assert_eq!(retry["method"], "session/restore_tool_call");
    assert_eq!(retry["params"]["paths"], json!(["README.md"]));
    assert_eq!(app.pending_command_responses.len(), 1);
}

fn request_restore(app: &mut App, transport: &ChannelTransport) {
    app.open_overlay(Overlay::Review);
    let keymap = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&keymap);
    for code in [KeyCode::Char(' '), KeyCode::Enter] {
        let action = resolve_key(app, &mut resolver, KeyEvent::new(code, KeyModifiers::NONE));
        apply_action(app, transport, action).unwrap();
    }
}

fn replayed_edit() -> Vec<RenderEvent> {
    ["pending", "completed"].into_iter().map(|status| decode_frame(&json!({
        "jsonrpc":"2.0", "method":"session/update", "params": {
            "sessionId":"review-session", "update":{
                "sessionUpdate":"tool_call_update", "toolCallId":"edit-batch", "title":"edit", "status":status,
                "rawInput":{"path":"README.md", "unified_diff":"@@ -1,1 +1,1 @@\n-old\n+new"}
            }
        }
    }).to_string())).collect()
}
