//! A question from the model, answered on the card with real key events.

use super::super::runtime::{handle_frame, run_core, AppInput};
use super::*;
use burin_tui_engine::{ChannelTransport, LocalHostResponder};
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use serde_json::json;
use tokio::sync::mpsc::unbounded_channel;

fn press(code: KeyCode) -> AppInput {
    AppInput::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

/// Ask with three choices over a half-written message, send `inputs`, and
/// return the answer Harn gets. The last input must close the card.
async fn answer(multiple: bool, inputs: Vec<AppInput>) -> String {
    let (transport, mut replies) = ChannelTransport::for_test();
    let responder = LocalHostResponder::new();
    let mut app = App::new();
    app.session_id = Some("s1".into());
    app.active_prompt_id = Some(5);
    app.composer.insert_str("half a message");
    let frame = json!({
        "jsonrpc": "2.0", "id": 31, "method": "host/call",
        "params": { "name": "interaction.ask", "args": {
            "question": "Which folder?", "options": ["src", "docs", "tests"], "multiple": multiple
        }}
    });
    handle_frame(
        &mut app,
        &transport,
        &responder,
        true,
        &frame.to_string(),
        &mut |_| Ok(()),
    )
    .expect("frame");
    assert!(app.approval.is_some() && app.composer.is_empty());
    app.composer
        .attach_image("image/png", "QUJD", 3, "clipboard");

    let (keys, key_rx) = unbounded_channel();
    for input in inputs {
        keys.send(input).expect("key");
    }
    let (frames, mut frame_rx) = unbounded_channel::<String>();
    let mut frames = Some(frames);
    tokio::time::timeout(
        std::time::Duration::from_secs(5),
        run_core(
            &mut app,
            &transport,
            key_rx,
            &mut frame_rx,
            &burin_tui_input::KeyMap::defaults(),
            &responder,
            |app| {
                if app.approval.is_none() {
                    drop(frames.take());
                }
                Ok(())
            },
        ),
    )
    .await
    .expect("the last key closes the card")
    .expect("run core");

    assert_eq!(app.composer.text(), "half a message", "the draft is back");
    assert_eq!(app.composer.images().len(), 1, "with the pasted image");
    let reply = replies.try_recv().expect("one answer");
    assert_eq!(reply["id"], json!(31));
    assert!(replies.try_recv().is_err(), "only one answer");
    reply["result"].as_str().expect("text").to_string()
}

#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn a_question_sends_only_what_the_person_chose_or_typed() {
    use KeyCode::{Char, Down, Enter, Esc};
    let none = crate::core::question::NO_ANSWER;
    let paste = |text: &str| vec![AppInput::Paste(text.into()), press(Enter)];
    for (case, multiple, inputs, expected) in [
        (
            "a number marks, Enter sends",
            false,
            vec![press(Char('2')), press(Enter)],
            "docs",
        ),
        (
            "arrows, after Enter with nothing chosen",
            false,
            vec![press(Enter), press(Down), press(Down), press(Enter)],
            "docs",
        ),
        (
            "text that starts with a number",
            false,
            paste("3 files"),
            "3 files",
        ),
        (
            "several lines that start with a number",
            false,
            paste("1\nand more"),
            "1\nand more",
        ),
        ("a number that is no choice", false, paste("7"), "7"),
        (
            "two numbers where one answer is allowed",
            false,
            paste("1, 3"),
            "1, 3",
        ),
        (
            "two numbers where several are allowed",
            true,
            paste("3, 1"),
            "src; tests",
        ),
        (
            "Escape after marking a choice",
            false,
            vec![press(Char('1')), press(Esc)],
            none,
        ),
    ] {
        assert_eq!(answer(multiple, inputs).await, expected, "{case}");
    }
}
