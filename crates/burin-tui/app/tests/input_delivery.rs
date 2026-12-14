//! Ordering and bounded delivery at the terminal channel's owning loop.

use std::sync::Arc;

use burin_tui_app::core::{run_core, run_core_with_mode, App, AppInput};
use burin_tui_engine::{ChannelTransport, LocalHostResponder};
use burin_tui_input::KeyMap;
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use tokio::sync::mpsc;

fn key(code: KeyCode) -> AppInput {
    AppInput::Key(KeyEvent::from(code))
}

#[tokio::test]
async fn typing_paste_resize_and_focus_keep_their_order_before_quit() {
    let (transport, _requests) = ChannelTransport::for_test();
    let (tx, mut keys) = mpsc::unbounded_channel();
    let (_frames_tx, mut frames) = mpsc::unbounded_channel();
    let mut app = App::new();
    for input in [
        key(KeyCode::Char('a')),
        key(KeyCode::Char('b')),
        key(KeyCode::Char('c')),
        key(KeyCode::Left),
        AppInput::Paste("界".into()),
        AppInput::Resize,
        AppInput::Focus(false),
        key(KeyCode::Char('d')),
        AppInput::Key(KeyEvent::new(KeyCode::Char('c'), KeyModifiers::CONTROL)),
        key(KeyCode::Char('x')),
    ] {
        tx.send(input).unwrap();
    }
    let mut painted = Vec::new();
    run_core_with_mode(
        &mut app,
        &transport,
        &mut keys,
        &mut frames,
        &KeyMap::defaults(),
        Arc::new(LocalHostResponder::new()),
        true,
        |app| {
            painted.push(app.composer.text());
            Ok(())
        },
    )
    .await
    .unwrap();
    assert_eq!(app.composer.text(), "ab界dc");
    assert!(!app.terminal_focused);
    assert!(app.should_quit);
    assert_eq!(
        keys.try_recv().unwrap(),
        key(KeyCode::Char('x')),
        "quit must not consume later input"
    );
    assert_eq!(
        painted.last().unwrap(),
        "ab界dc",
        "resize and editing still repaint"
    );
}

#[tokio::test]
async fn restart_leaves_following_input_for_the_reconnected_loop() {
    let (transport, _requests) = ChannelTransport::for_test();
    let (tx, mut keys) = mpsc::unbounded_channel();
    let (_frames_tx, mut frames) = mpsc::unbounded_channel();
    let mut app = App::new();
    app.session_id = Some("input-delivery-session".into());
    app.restart_harn_supported = true;
    app.composer.insert_str("/restart-harn");
    tx.send(key(KeyCode::Enter)).unwrap();
    tx.send(AppInput::Paste("after reconnect".into())).unwrap();
    drop(tx);
    let keymap = KeyMap::defaults();
    let responder = Arc::new(LocalHostResponder::new());
    run_core_with_mode(
        &mut app,
        &transport,
        &mut keys,
        &mut frames,
        &keymap,
        responder.clone(),
        true,
        |_| Ok(()),
    )
    .await
    .unwrap();
    assert!(app.restart_harn_requested);
    assert_eq!(keys.len(), 1, "restart must retain queued input");
    app.restart_harn_requested = false;
    run_core_with_mode(
        &mut app,
        &transport,
        &mut keys,
        &mut frames,
        &keymap,
        responder,
        true,
        |_| Ok(()),
    )
    .await
    .unwrap();
    assert_eq!(app.composer.text(), "after reconnect");
}

#[tokio::test]
async fn a_continuous_burst_yields_between_bounded_batches_without_losing_text() {
    let (transport, _requests) = ChannelTransport::for_test();
    let (tx, keys) = mpsc::unbounded_channel();
    let (_frames_tx, mut frames) = mpsc::unbounded_channel();
    let mut app = App::new();
    let payload = format!("WRAP_START {} WRAP_END", "界a".repeat(400));
    for c in payload.chars() {
        tx.send(key(KeyCode::Char(c))).unwrap();
    }
    drop(tx);
    let mut paints = Vec::new();
    run_core(
        &mut app,
        &transport,
        keys,
        &mut frames,
        &KeyMap::defaults(),
        &LocalHostResponder::new(),
        |app| {
            paints.push(app.composer.text());
            Ok(())
        },
    )
    .await
    .unwrap();
    assert_eq!(app.composer.text(), payload);
    assert_eq!(paints.last().unwrap(), &payload);
    assert!(
        paints.len() > 2,
        "continuous input must yield between batches"
    );
    for pair in paints.windows(2) {
        let delivered = pair[1].chars().count() - pair[0].chars().count();
        assert!(
            delivered <= 256,
            "input must leave room for other event sources"
        );
    }
}
