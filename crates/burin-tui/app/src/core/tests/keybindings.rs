use super::super::actions::{apply_action, resolve_key, Action, EditOp};
use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_input::{ChordResolver, KeyMap, KeybindingEntry};
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};

#[test]
fn composer_word_editing_commands_can_be_rebound_and_unbound() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.composer.insert_str("foo bar");
    let map = KeyMap::with_user_entries(&[
        KeybindingEntry {
            key: "alt+h".to_string(),
            command: "tui.prompt.moveWordLeft".to_string(),
            when: None,
        },
        KeybindingEntry {
            key: "ctrl+w".to_string(),
            command: "-tui.prompt.deleteWordBefore".to_string(),
            when: None,
        },
    ]);
    let mut resolver = ChordResolver::new(&map);

    let rebound = resolve_key(
        &app,
        &mut resolver,
        KeyEvent::new(KeyCode::Char('h'), KeyModifiers::ALT),
    );
    assert_eq!(rebound, Action::Edit(EditOp::WordLeft));
    apply_action(&mut app, &transport, rebound).expect("rebound word-left");
    assert_eq!(
        app.composer.cursor(),
        (0, 4),
        "the rebound command should fire against the real composer state",
    );

    assert_eq!(
        resolve_key(&app, &mut resolver, ctrl(KeyCode::Char('w'))),
        Action::Ignore,
        "removing the default must not leave a hard-coded raw-key fallback",
    );
}
