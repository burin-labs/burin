use super::{park_approval, press};
use crate::core::{apply_action, resolve_key, Action, App};
use burin_tui_engine::ChannelTransport;
use burin_tui_input::{ChordResolver, KeyMap};
use burin_tui_render::{ApprovalRequest, RenderConfig, FOLLOW_TRANSCRIPT_TAIL};
use burin_tui_state::MessageRole;
use ratatui::backend::TestBackend;
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use ratatui::Terminal;
use serde_json::json;

#[test]
fn approval_keeps_transcript_paging_available() {
    let (transport, _requests) = ChannelTransport::for_test();
    let mut app = App::new();
    for index in 0..20 {
        app.timeline
            .append_message(MessageRole::User, format!("approval context row {index}"));
    }
    park_approval(
        &mut app,
        ApprovalRequest::with_local_decision_options("hitl_s", "write", "write big.rs")
            .with_detail("long detail\n".repeat(30)),
        json!(1),
    );
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    let model = app.view();
    let config = RenderConfig::resolve(false, model.theme, model.runtime.mode(), false);
    let mut terminal = Terminal::new(TestBackend::new(80, 24)).expect("test terminal");
    terminal
        .draw(|frame| {
            let _ = crate::view::draw(frame, &model, &config);
        })
        .expect("draw transcript behind approval");
    assert!(app.transcript_cache.viewport_max_scroll() > 0);
    let page = (app.visible_turns as i32 / 2).max(1);
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::PageUp)),
        Action::Scroll(-page)
    );
    apply_action(&mut app, &transport, Action::Scroll(-page)).expect("page transcript up");
    assert_ne!(app.scroll, FOLLOW_TRANSCRIPT_TAIL);
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::PageDown)),
        Action::Scroll(page),
        "plain PageDown reads the transcript behind the approval"
    );
    apply_action(&mut app, &transport, Action::Scroll(page)).expect("page transcript down");
    assert_eq!(app.scroll, FOLLOW_TRANSCRIPT_TAIL);
    assert_eq!(
        resolve_key(
            &app,
            &mut resolver,
            KeyEvent::new(KeyCode::PageDown, KeyModifiers::CONTROL),
        ),
        Action::ApprovalScrollDetail(10),
        "Ctrl+PageDown remains available for the approval detail"
    );
}
