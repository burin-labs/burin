//! A question from the model, answered on the card with real key events.

use super::super::runtime::{handle_frame, run_core, AppInput};
use super::*;
use burin_tui_engine::{ChannelTransport, LocalHostResponder};
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use serde_json::{json, Value};
use tokio::sync::mpsc::unbounded_channel;

fn press(code: KeyCode) -> AppInput {
    AppInput::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn ask(app: &mut App, transport: &ChannelTransport, multiple: bool) {
    ask_with(app, transport, json!({ "multiple": multiple }));
}

fn ask_with(app: &mut App, transport: &ChannelTransport, fields: Value) {
    let mut question = json!({ "question": "Which folder?", "options": ["src", "docs", "tests"] });
    question
        .as_object_mut()
        .expect("an object")
        .extend(fields.as_object().expect("fields").clone());
    request(
        app,
        transport,
        "host/call",
        json!({ "name": "interaction.ask", "args": question }),
    );
}

fn request(app: &mut App, transport: &ChannelTransport, method: &str, params: Value) {
    let frame = json!({ "jsonrpc": "2.0", "id": 31, "method": method, "params": params });
    let responder = LocalHostResponder::new();
    handle_frame(
        app,
        transport,
        &responder,
        true,
        &frame.to_string(),
        &mut |_| Ok(()),
    )
    .expect("frame");
}

/// Ask with three choices over a half-written message, send `inputs`, and
/// return the answer Harn gets. The last input must close the card.
async fn answer(fields: Value, inputs: Vec<AppInput>) -> String {
    let (transport, mut replies) = ChannelTransport::for_test();
    let responder = LocalHostResponder::new();
    let mut app = App::new();
    app.session_id = Some("s1".into());
    app.active_prompt_id = Some(5);
    app.composer.insert_str("half a message");
    ask_with(&mut app, &transport, fields);
    assert!(app.approval.is_some() && app.composer.is_empty());
    assert!(app.approval_ignores_keys(), "typing goes on for a moment");
    tokio::time::advance(std::time::Duration::from_millis(500)).await;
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
        let fields = json!({ "multiple": multiple });
        assert_eq!(answer(fields, inputs).await, expected, "{case}");
    }
}

/// A question that says which choices mean yes takes no other text.
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn a_question_that_names_its_yes_takes_only_a_choice() {
    use KeyCode::{Char, Enter};
    let inputs = vec![
        AppInput::Paste("yes please".into()),
        press(Enter),
        press(Char('2')),
        press(Enter),
    ];
    let fields = json!({ "yes_options": ["src"] });
    assert_eq!(answer(fields, inputs).await, "docs");
}

#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn a_card_waits_until_a_key_is_entered_and_never_gets_its_text() {
    for question in [true, false] {
        let root = crate::core::tests::canonical_tempdir().expect("project");
        let store = root.path().join("credentials.json");
        let _env = burin_tui_util::test_env::first_run(
            &root.path().join("no-catalog.json"),
            &root.path().join("config"),
            &store,
        );
        let (transport, mut replies) = ChannelTransport::for_test();
        let mut app = App::new_with_project_root(root.path().to_string_lossy().into_owned());
        app.session_id = Some("s1".into());
        app.active_prompt_id = Some(5);
        app.begin_credential_entry("openrouter");
        app.composer.insert_plain_str("made-");
        if question {
            ask(&mut app, &transport, false);
        } else {
            request(
                &mut app,
                &transport,
                "session/request_permission",
                permission_params("t1", "t1", "edit", json!({ "path": "a.rs" })),
            );
        }
        assert!(app.approval.is_none(), "the card waits");

        let (keys, key_rx) = unbounded_channel();
        keys.send(AppInput::Paste("up-key".into())).expect("paste");
        // The second Enter comes too late for the key and too early for the card.
        for code in [KeyCode::Enter, KeyCode::Enter] {
            keys.send(press(code)).expect("key");
        }
        let (frames, mut frame_rx) = unbounded_channel::<String>();
        let mut frames = Some(frames);
        let mut screens = String::new();
        let keymap = burin_tui_input::KeyMap::defaults();
        let responder = LocalHostResponder::new();
        let turn = run_core(
            &mut app,
            &transport,
            key_rx,
            &mut frame_rx,
            &keymap,
            &responder,
            |app| {
                if let Some(open) = app.approval.as_ref() {
                    if screens.is_empty() {
                        keys.send(press(KeyCode::Esc)).expect("key");
                    }
                    screens.push_str(&format!("{:?} {}", open.request, open.state.typed));
                }
                if !screens.is_empty() && app.approval.is_none() {
                    drop(frames.take());
                }
                Ok(())
            },
        );
        tokio::time::timeout(std::time::Duration::from_secs(5), turn)
            .await
            .expect("the card opens after the key")
            .expect("run core");

        assert_eq!(
            burin_tui_host::ProviderCredentialStore::file(&store)
                .get("openrouter")
                .expect("stored key")
                .as_deref(),
            Some("made-up-key")
        );
        let reply = replies.try_recv().expect("the request is answered");
        assert_eq!(reply["id"], json!(31));
        if question {
            assert_eq!(reply["result"], json!(crate::core::question::NO_ANSWER));
        } else {
            assert_eq!(reply["result"]["outcome"]["outcome"], json!("cancelled"));
        }
        assert!(!format!("{screens}{reply}").contains("up-key"));
    }
}
