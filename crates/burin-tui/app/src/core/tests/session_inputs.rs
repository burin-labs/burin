use super::*;
use crate::core::actions::{apply_action, submit_prompt, submit_prompt_without_checkpoint, Action};
use burin_tui_host::session_inputs::SessionInputManager;

fn private_app(root: &std::path::Path) -> App {
    let mut app = App::new_with_project_root(root.to_string_lossy().into_owned());
    app.session_inputs = std::sync::Arc::new(SessionInputManager::new(None, None));
    app.session_id = Some("s1".into());
    app
}

#[derive(Clone, Copy)]
enum PrivateTransferFailure {
    Untrusted,
    Disconnected,
}

struct RefusingInputTransport {
    inner: ChannelTransport,
    failure: PrivateTransferFailure,
}

impl burin_tui_engine::Transport for RefusingInputTransport {
    fn send(&self, request: Value) -> anyhow::Result<()> {
        if matches!(self.failure, PrivateTransferFailure::Disconnected) {
            anyhow::bail!("test runtime disconnected");
        }
        burin_tui_engine::Transport::send(&self.inner, request)
    }

    fn take_frames(&mut self) -> Option<tokio::sync::mpsc::UnboundedReceiver<String>> {
        burin_tui_engine::Transport::take_frames(&mut self.inner)
    }
}

impl burin_tui_engine::AcpClientTransport for RefusingInputTransport {
    fn accepts_private_inputs(&self) -> bool {
        matches!(self.failure, PrivateTransferFailure::Disconnected)
    }

    fn next_id(&self) -> u64 {
        burin_tui_engine::AcpClientTransport::next_id(&self.inner)
    }
}

#[test]
fn refused_private_transport_preserves_a_submitted_message_for_retry() {
    failed_private_transfer_submission_case(PrivateTransferFailure::Untrusted, false);
}

#[test]
fn disconnected_private_transport_preserves_a_submitted_message_for_retry() {
    failed_private_transfer_submission_case(PrivateTransferFailure::Disconnected, false);
}

#[test]
fn stop_hands_back_a_message_a_refused_private_transport_held() {
    failed_private_transfer_submission_case(PrivateTransferFailure::Untrusted, true);
}

#[test]
fn stop_hands_back_a_message_a_disconnected_private_transport_held() {
    failed_private_transfer_submission_case(PrivateTransferFailure::Disconnected, true);
}

fn failed_private_transfer_submission_case(failure: PrivateTransferFailure, stop: bool) {
    let directory = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, mut frames) = ChannelTransport::for_test();
    let mut app = private_app(directory.path());
    run_command(&mut app, &transport, "/variables add REGION --session").unwrap();
    app.composer.insert_str("west");
    submit_prompt(&mut app, &transport).unwrap();
    let initial = frames.try_recv().unwrap();
    apply_render_event(
        &mut app,
        &RenderEvent::Error {
            id: initial["id"].clone(),
            code: -32602,
            message: "Transfer refused".into(),
            data: None,
        },
    );
    let (inner, mut refused_frames) = ChannelTransport::for_test();
    let refusal = RefusingInputTransport { inner, failure };
    let text = "Keep this message until the inputs are ready";
    app.composer.insert_str(text);
    assert!(submit_prompt_without_checkpoint(&mut app, &refusal).is_err());
    assert!(app.composer.is_empty());
    assert_eq!(app.queued_prompts.len(), 1);
    assert_eq!(app.queued_prompts[0].text, text);
    assert_eq!(
        app.queued_prompts[0].target_session_id.as_deref(),
        Some("s1")
    );
    assert_eq!(
        app.queued_prompts[0].blocks,
        vec![json!({"type":"text","text":text})]
    );
    let echoed_id = app.queued_prompts[0].echoed_message_id.clone();
    assert!(app.input_sync_pending_or_failed());
    assert!(!app.request_queued_prompt_delivery(&transport).unwrap());
    assert!(frames.try_recv().is_err());
    assert!(refused_frames.try_recv().is_err());
    if stop {
        apply_action(&mut app, &transport, Action::CancelTurn).unwrap();
        assert!(app.queued_prompts.is_empty());
        assert_eq!(app.composer.text(), text);
    }
    run_command(&mut app, &transport, "/secrets retry").unwrap();
    let retry = frames.try_recv().unwrap();
    assert_eq!(retry["method"], burin_tui_protocol::method::SESSION_INPUTS);
    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: retry["id"].clone(),
            result: json!({"applied":true,"inputs":[{"name":"REGION","value":"west"}]}),
        },
    );
    assert!(app.session_inputs_ready());
    assert_eq!(
        app.request_queued_prompt_delivery(&transport).unwrap(),
        !stop
    );
    assert!(app.queued_prompts.is_empty());
    if !stop {
        let prompt = frames.try_recv().unwrap();
        assert_eq!(prompt["method"], burin_tui_protocol::method::SESSION_PROMPT);
        assert_eq!(prompt["params"]["sessionId"], "s1");
        assert_eq!(prompt["params"]["prompt"][0]["text"], text);
    }
    assert!(frames.try_recv().is_err());
    assert_eq!(
        app.timeline
            .messages()
            .filter(|message| message.text == text)
            .count(),
        usize::from(!stop)
    );
    assert_eq!(
        app.timeline
            .messages()
            .any(|message| message.id == echoed_id),
        !stop
    );
}

#[test]
fn private_entry_preserves_large_paste_bytes() {
    private_paste_case("private-large-paste-canary".repeat(1500));
}

#[test]
fn private_entry_preserves_many_pasted_lines() {
    private_paste_case("private-many-lines-canary\n".repeat(1000));
}

fn private_paste_case(value: String) {
    let directory = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, mut frames) = ChannelTransport::for_test();
    let mut app = private_app(directory.path());
    run_command(
        &mut app,
        &transport,
        "/secrets add SERVICE_KEY --session --keep-clipboard",
    )
    .unwrap();
    apply_action(&mut app, &transport, Action::Paste(value.clone())).unwrap();
    submit_prompt(&mut app, &transport).unwrap();
    let transfer = frames.try_recv().unwrap();
    assert_eq!(
        transfer["method"],
        burin_tui_protocol::method::SESSION_INPUTS
    );
    assert!(
        transfer
            .pointer("/params/command/snapshot/inputs/0/value")
            .and_then(Value::as_str)
            == Some(value.as_str()),
        "the private transfer must contain all {} pasted bytes",
        value.len()
    );
    assert!(frames.try_recv().is_err());
    assert!(app.input_history.is_empty());
    assert!(app.composer.is_empty());
    assert!(app.composer.pastes().is_empty());
    let transcript = burin_tui_state::transcript_markdown(
        app.timeline.iter(),
        burin_tui_state::TranscriptDensity::Full,
    );
    assert!(!transcript.contains("private-large-paste-canary"));
    assert!(!transcript.contains("private-many-lines-canary"));
}

#[test]
fn private_entry_sends_only_a_private_transfer_and_never_records_the_value() {
    let directory = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, mut frames) = ChannelTransport::for_test();
    let mut app = private_app(directory.path());
    run_command(
        &mut app,
        &transport,
        "/secrets add SERVICE_KEY --session --keep-clipboard",
    )
    .unwrap();
    apply_action(
        &mut app,
        &transport,
        Action::Paste("opaque-terminal-canary\nsecond-line".into()),
    )
    .unwrap();
    assert!(app.composer_menu.is_none());
    let backend = ratatui::backend::TestBackend::new(100, 30);
    let mut terminal = ratatui::Terminal::new(backend).unwrap();
    terminal
        .draw(|frame| {
            crate::view::draw(
                frame,
                &app.view(),
                &burin_tui_render::RenderConfig::default(),
            );
        })
        .unwrap();
    let visible: String = terminal
        .backend()
        .buffer()
        .content
        .iter()
        .map(|cell| cell.symbol())
        .collect();
    assert_eq!(app.view().pending_credential_label, Some("SERVICE_KEY"));
    assert!(!visible.contains("opaque-terminal-canary"));
    assert!(!visible.contains("second-line"));
    submit_prompt(&mut app, &transport).unwrap();
    assert!(app.composer.is_empty());
    assert!(app.pending_credential_entry.is_none());
    assert!(app.input_history.is_empty());
    assert_eq!(app.session_inputs.list(0)[0].spec.name, "SERVICE_KEY");
    let transfer = frames.try_recv().unwrap();
    assert_eq!(
        transfer["method"],
        burin_tui_protocol::method::SESSION_INPUTS
    );
    assert!(
        frames.try_recv().is_err(),
        "no prompt may contain the private input"
    );
    assert!(!app.session_inputs_ready());
    assert!(!apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: transfer["id"].clone(),
            result: json!({"applied":true,"inputs":[{"name":"SERVICE_KEY"}]}),
        },
    ));
    assert!(app.session_inputs_ready());
    let transcript = burin_tui_state::transcript_markdown(
        app.timeline.iter(),
        burin_tui_state::TranscriptDensity::Full,
    );
    assert!(!transcript.contains("opaque-terminal-canary"));
}

#[test]
fn invalid_inline_values_stay_out_of_history_and_requests() {
    let directory = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, mut frames) = ChannelTransport::for_test();
    let mut app = private_app(directory.path());
    app.composer
        .insert_str("/secrets add SERVICE_KEY inline-value-canary");
    submit_prompt(&mut app, &transport).unwrap();
    assert!(app.session_inputs.list(0).is_empty());
    assert!(app.input_history.is_empty());
    assert!(frames.try_recv().is_err());
    assert!(!app.notice_text().unwrap().contains("inline-value-canary"));
}

#[test]
fn rejected_transfers_block_prompts_until_an_explicit_retry() {
    let directory = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, mut frames) = ChannelTransport::for_test();
    let mut app = private_app(directory.path());
    run_command(&mut app, &transport, "/variables add REGION --session").unwrap();
    assert!(app.notice_text().unwrap().contains("visible to the agent"));
    app.composer.insert_str("west");
    submit_prompt(&mut app, &transport).unwrap();
    assert!(app
        .notice_text()
        .unwrap()
        .contains("value is visible to the agent"));
    let transfer = frames.try_recv().unwrap();
    assert!(!apply_render_event(
        &mut app,
        &RenderEvent::Error {
            id: transfer["id"].clone(),
            code: -32602,
            message: "Transfer refused".into(),
            data: None,
        },
    ));
    assert!(app.input_sync_pending_or_failed());
    assert!(!app.session_inputs_ready());
    run_command(&mut app, &transport, "/secrets retry").unwrap();
    let retry = frames.try_recv().unwrap();
    assert_eq!(retry["method"], burin_tui_protocol::method::SESSION_INPUTS);
    assert_ne!(transfer["id"], retry["id"]);
    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: retry["id"].clone(),
            result: json!({"applied":true,"inputs":[{"name":"REGION","value":"west"}]}),
        },
    );
    assert!(app.session_inputs_ready());
}

#[test]
fn shared_defaults_reach_the_terminal_entry_without_per_entry_flags() {
    let directory = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, _frames) = ChannelTransport::for_test();
    let mut app = private_app(directory.path());
    let preferences = directory.path().join("input-preferences.json");
    app.session_inputs =
        std::sync::Arc::new(SessionInputManager::new(Some(preferences.clone()), None));
    run_command(
        &mut app,
        &transport,
        "/secrets defaults --minutes 2 --keep-clipboard",
    )
    .unwrap();
    app.session_inputs = std::sync::Arc::new(SessionInputManager::new(Some(preferences), None));
    run_command(&mut app, &transport, "/secrets add SERVICE_KEY").unwrap();
    let pending = app.pending_credential_entry.as_ref().unwrap();
    let crate::core::app::PendingCredentialTarget::SessionInput {
        spec,
        erase_clipboard,
        ..
    } = &pending.target
    else {
        panic!("the entry must use the private input controls")
    };
    assert!(matches!(
        spec.lifetime,
        burin_tui_host::session_inputs::InputLifetime::Until { .. }
    ));
    assert!(!erase_clipboard);
}

#[test]
fn private_entry_keeps_the_quit_key_available() {
    use burin_tui_input::{ChordResolver, KeyMap};
    use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
    let directory = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, mut frames) = ChannelTransport::for_test();
    let mut app = private_app(directory.path());
    run_command(&mut app, &transport, "/secrets add KEY --session").unwrap();
    app.composer.insert_str("unsubmitted-quit-canary");
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    let action = crate::core::actions::resolve_key(
        &app,
        &mut resolver,
        KeyEvent::new(KeyCode::Char('c'), KeyModifiers::CONTROL),
    );
    assert_eq!(action, Action::Quit);
    apply_action(&mut app, &transport, action).unwrap();
    assert!(app.should_quit);
    assert!(app.pending_credential_entry.is_none());
    assert!(app.composer.is_empty());
    let sent: Vec<_> = std::iter::from_fn(|| frames.try_recv().ok()).collect();
    assert!(sent
        .iter()
        .any(|frame| frame["method"] == burin_tui_protocol::method::SESSION_CANCEL));
    assert!(sent.iter().all(
        |frame| frame["method"] != burin_tui_protocol::method::SESSION_PROMPT
            && !frame.to_string().contains("unsubmitted-quit-canary")
    ));
}

#[test]
fn using_a_saved_input_stops_the_active_turn_before_transferring_it() {
    saved_grant_case(false);
}

#[test]
fn private_entry_preserves_composer_edit_bindings() {
    use burin_tui_input::{ChordResolver, KeyMap};
    use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
    let directory = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, mut frames) = ChannelTransport::for_test();
    let mut app = private_app(directory.path());
    run_command(&mut app, &transport, "/secrets add KEY --session").unwrap();
    app.composer.insert_str("middle");
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    for (key, expected, inserted) in [('a', EditOp::Home, 'a'), ('e', EditOp::End, 'z')] {
        let action = crate::core::actions::resolve_key(
            &app,
            &mut resolver,
            KeyEvent::new(KeyCode::Char(key), KeyModifiers::CONTROL),
        );
        assert_eq!(action, Action::Edit(expected));
        apply_action(&mut app, &transport, action).unwrap();
        apply_action(&mut app, &transport, Action::Insert(inserted)).unwrap();
    }
    assert_eq!(app.composer.text(), "amiddlez");
    let command_undo = crate::core::actions::resolve_key(
        &app,
        &mut resolver,
        KeyEvent::new(KeyCode::Char('z'), KeyModifiers::SUPER),
    );
    assert_eq!(command_undo, Action::Edit(EditOp::Undo));
    apply_action(&mut app, &transport, command_undo).unwrap();
    assert_eq!(app.composer.text(), "amiddle");
    assert!(app.pending_credential_entry.is_some());
    assert!(app.input_history.is_empty());
    apply_action(&mut app, &transport, Action::CancelCredentialEntry).unwrap();
    let undo = crate::core::actions::resolve_key(
        &app,
        &mut resolver,
        KeyEvent::new(KeyCode::Char('z'), KeyModifiers::CONTROL),
    );
    assert_eq!(undo, Action::Edit(EditOp::Undo));
    apply_action(&mut app, &transport, undo).unwrap();
    assert!(
        app.composer.is_empty(),
        "undo after private entry must not restore its value"
    );
    assert!(frames.try_recv().is_err());
}

#[test]
fn a_failed_session_switch_never_delivers_its_queued_prompt_to_the_old_session() {
    queued_session_load_case(true, false);
}

#[test]
fn a_failed_session_switch_allows_explicit_discard_of_its_queued_prompt() {
    queued_session_load_case(true, true);
}

#[test]
fn a_successful_session_switch_delivers_its_queued_prompt_to_the_selected_session() {
    queued_session_load_case(false, false);
}

#[test]
fn messages_queued_during_a_switch_are_delivered_in_submission_order() {
    queued_submission_order_case(false);
}

#[test]
fn a_new_prompt_with_an_existing_transcript_row_cannot_jump_the_queue() {
    queued_submission_order_case(true);
}

fn queued_submission_order_case(second_already_echoed: bool) {
    let directory = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, mut frames) = ChannelTransport::for_test();
    let mut app = private_app(directory.path());
    app.session_load_supported = true;
    app.request_session_load(&transport, "s2", "Selected conversation")
        .unwrap();
    let load = std::iter::from_fn(|| frames.try_recv().ok())
        .find(|frame| frame["method"] == burin_tui_protocol::method::SESSION_LOAD)
        .unwrap();
    app.submit_text(&transport, "first queued message").unwrap();
    if second_already_echoed {
        let id = app
            .timeline
            .append_message(burin_tui_state::MessageRole::User, "second queued message");
        app.submit_prompt_blocks_with_existing_echo(
            &transport,
            "second queued message",
            vec![json!({"type":"text", "text":"second queued message"})],
            id,
            burin_tui_state::AgentMode::Agent,
        )
        .unwrap();
    } else {
        app.submit_text(&transport, "second queued message")
            .unwrap();
    }
    assert!(frames.try_recv().is_err());
    assert_eq!(app.queued_prompts.len(), 2);
    assert!(app
        .complete_session_load(&load["id"], &json!({"sessionId":"s2"}))
        .is_some());
    app.request_queued_prompt_delivery(&transport).unwrap();
    app.request_queued_prompt_delivery(&transport).unwrap();
    let prompt = frames
        .try_recv()
        .expect("the first queued prompt must reach the new conversation");
    assert_eq!(prompt["method"], burin_tui_protocol::method::SESSION_PROMPT);
    assert_eq!(prompt["params"]["sessionId"], "s2");
    assert_eq!(
        prompt["params"]["prompt"][0]["text"],
        "first queued message"
    );
    assert_eq!(app.queued_prompts.len(), 1);
    assert_eq!(app.queued_prompts[0].text, "second queued message");
    assert_eq!(
        app.timeline
            .messages()
            .filter(|message| message.role == burin_tui_state::MessageRole::User
                && message.text == "first queued message")
            .count(),
        1
    );
}

#[test]
fn a_held_message_for_another_conversation_cannot_block_the_active_conversations_queue() {
    let directory = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, mut frames) = ChannelTransport::for_test();
    let mut app = private_app(directory.path());
    app.session_load_supported = true;
    app.request_session_load(&transport, "s2", "Unavailable conversation")
        .unwrap();
    let load = std::iter::from_fn(|| frames.try_recv().ok())
        .find(|frame| frame["method"] == burin_tui_protocol::method::SESSION_LOAD)
        .unwrap();
    app.composer.insert_str("waiting for s2");
    submit_prompt_without_checkpoint(&mut app, &transport).unwrap();
    apply_render_event(
        &mut app,
        &RenderEvent::Error {
            id: load["id"].clone(),
            code: -32603,
            message: "Unavailable".into(),
            data: None,
        },
    );
    app.active_prompt_id = Some(7);
    app.mid_turn_delivery = burin_tui_util::session_config::MidTurnDelivery::Queue;
    app.composer.insert_str("next message for s1");
    submit_prompt_without_checkpoint(&mut app, &transport).unwrap();
    // Harn holds the mid-turn message; the held s2 message does not delay it.
    let prompt = std::iter::from_fn(|| frames.try_recv().ok())
        .find(|frame| frame["method"] == burin_tui_protocol::method::SESSION_PROMPT)
        .expect("the active conversation's message must be delivered");
    assert_eq!(prompt["params"]["delivery"], "queue");
    assert_eq!(prompt["params"]["sessionId"], "s1");
    assert!(prompt["params"]["prompt"]
        .to_string()
        .contains("next message for s1"));
    assert_eq!(app.queued_prompts.len(), 1);
    assert_eq!(app.queued_prompts[0].text, "waiting for s2");
}

#[test]
fn an_old_conversations_queued_message_cannot_follow_a_successful_switch() {
    let directory = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, mut frames) = ChannelTransport::for_test();
    let mut app = private_app(directory.path());
    app.session_load_supported = true;
    app.active_prompt_id = Some(7);
    app.mid_turn_delivery = burin_tui_util::session_config::MidTurnDelivery::Queue;
    app.composer
        .insert_str("message for the original conversation");
    submit_prompt_without_checkpoint(&mut app, &transport).unwrap();
    app.active_prompt_id = None;
    app.request_session_load(&transport, "s2", "Another conversation")
        .unwrap();
    let before_load: Vec<_> = std::iter::from_fn(|| frames.try_recv().ok()).collect();
    let held = before_load
        .iter()
        .find(|frame| frame["method"] == burin_tui_protocol::method::SESSION_PROMPT)
        .expect("Harn holds the mid-turn message");
    assert_eq!(held["params"]["delivery"], "queue");
    assert_eq!(
        held["params"]["sessionId"], "s1",
        "the message is held by the conversation it was written in"
    );
    let load = before_load
        .iter()
        .find(|frame| frame["method"] == burin_tui_protocol::method::SESSION_LOAD)
        .unwrap();
    assert!(app
        .complete_session_load(&load["id"], &json!({"sessionId":"s2"}))
        .is_some());
    app.request_queued_prompt_delivery(&transport).unwrap();
    app.request_queued_prompt_delivery(&transport).unwrap();
    let sent: Vec<_> = std::iter::from_fn(|| frames.try_recv().ok()).collect();
    assert!(
        sent.iter()
            .all(|frame| frame["method"] != burin_tui_protocol::method::SESSION_PROMPT),
        "the original conversation's prompt reached the new one: {sent:?}"
    );
    assert!(app.queued_prompts.is_empty());
    assert!(
        app.pending_steering.is_empty(),
        "the new conversation shows no row for a message the old one holds"
    );
}

#[test]
fn a_prompt_submitted_while_the_selected_conversation_is_restoring_is_kept() {
    let directory = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, mut frames) = ChannelTransport::for_test();
    let mut app = private_app(directory.path());
    app.session_load_supported = true;
    app.request_session_load(&transport, "s2", "Selected conversation")
        .unwrap();
    let load = std::iter::from_fn(|| frames.try_recv().ok())
        .find(|frame| frame["method"] == burin_tui_protocol::method::SESSION_LOAD)
        .unwrap();
    let completion = app
        .complete_session_load(&load["id"], &json!({"sessionId":"s2"}))
        .unwrap();
    app.begin_session_recap_restore(completion);
    app.composer.insert_str("keep this message during restore");
    submit_prompt_without_checkpoint(&mut app, &transport).unwrap();
    assert!(app.composer.is_empty());
    assert_eq!(
        app.queued_prompts.len(),
        1,
        "submitted text must not disappear during restore"
    );
    assert_eq!(
        app.queued_prompts[0].text,
        "keep this message during restore"
    );
    assert!(!app.request_queued_prompt_delivery(&transport).unwrap());
    assert!(std::iter::from_fn(|| frames.try_recv().ok())
        .all(|frame| frame["method"] != burin_tui_protocol::method::SESSION_PROMPT));
}

fn queued_session_load_case(fail_first: bool, discard: bool) {
    use burin_tui_input::{ChordResolver, KeyMap};
    use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
    let directory = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, mut frames) = ChannelTransport::for_test();
    let mut app = private_app(directory.path());
    app.session_load_supported = true;
    app.request_session_load(&transport, "s2", "Selected conversation")
        .unwrap();
    let mut load = std::iter::from_fn(|| frames.try_recv().ok())
        .find(|frame| frame["method"] == burin_tui_protocol::method::SESSION_LOAD)
        .expect("the real load request must be sent");
    app.composer.insert_str("message for selected conversation");
    submit_prompt_without_checkpoint(&mut app, &transport).unwrap();
    assert_eq!(app.queued_prompts.len(), 1);
    assert!(!app.request_queued_prompt_delivery(&transport).unwrap());
    assert!(frames.try_recv().is_err());
    if fail_first {
        apply_render_event(
            &mut app,
            &RenderEvent::Error {
                id: load["id"].clone(),
                code: -32603,
                message: "Selected conversation unavailable".into(),
                data: None,
            },
        );
        assert!(app.pending_session_load.is_none());
        assert_eq!(app.session_id.as_deref(), Some("s1"));
        let delivered = app.request_queued_prompt_delivery(&transport).unwrap();
        let emitted: Vec<_> = std::iter::from_fn(|| frames.try_recv().ok()).collect();
        assert!(
            emitted
                .iter()
                .all(|frame| frame["method"] != burin_tui_protocol::method::SESSION_PROMPT),
            "a prompt reached the old conversation: {emitted:?}"
        );
        assert!(!delivered);
        assert_eq!(app.queued_prompts.len(), 1);
        assert!(emitted.is_empty());
        if discard {
            let map = KeyMap::defaults();
            let mut resolver = ChordResolver::new(&map);
            let action = crate::core::actions::resolve_key(
                &app,
                &mut resolver,
                KeyEvent::new(KeyCode::Esc, KeyModifiers::NONE),
            );
            assert_eq!(action, Action::CancelTurn);
            apply_action(&mut app, &transport, action).unwrap();
            assert!(app.queued_prompts.is_empty());
            assert!(app.composer.is_empty(), "it was for another conversation");
            let notice = app.ui.notice().expect("a notice").text.clone();
            assert!(notice.contains("discarded: 1"), "{notice}");
            assert!(std::iter::from_fn(|| frames.try_recv().ok())
                .all(|frame| frame["method"] != burin_tui_protocol::method::SESSION_PROMPT));
            return;
        }
        app.request_session_load(&transport, "s2", "Selected conversation")
            .unwrap();
        load = std::iter::from_fn(|| frames.try_recv().ok())
            .find(|frame| frame["method"] == burin_tui_protocol::method::SESSION_LOAD)
            .unwrap();
    }
    assert!(app
        .complete_session_load(&load["id"], &json!({"sessionId":"s2"}))
        .is_some());
    assert!(!app.session_inputs_ready());
    assert!(app.request_queued_prompt_delivery(&transport).unwrap());
    assert!(
        app.session_inputs_ready(),
        "a never-granted empty input set is acknowledged locally"
    );
    assert_eq!(app.queued_prompts.len(), 1);
    assert!(frames.try_recv().is_err());
    assert!(app.request_queued_prompt_delivery(&transport).unwrap());
    let prompt = std::iter::from_fn(|| frames.try_recv().ok())
        .find(|frame| frame["method"] == burin_tui_protocol::method::SESSION_PROMPT)
        .unwrap();
    assert_eq!(prompt["params"]["sessionId"], "s2");
    assert!(app.queued_prompts.is_empty());
}

#[test]
fn a_variable_command_cannot_grant_a_saved_secret() {
    saved_grant_case(true);
}

fn saved_grant_case(wrong_kind: bool) {
    use burin_tui_host::session_inputs::{InputKind, InputRetention};
    use burin_tui_util::test_env::EnvGuard;
    let environment = EnvGuard::new(&[
        "BURIN_SKIP_KEYCHAIN",
        "BURIN_CREDENTIAL_FILE_KEY",
        "BURIN_CREDENTIAL_STORE_PATH",
    ]);
    environment.set("BURIN_CREDENTIAL_FILE_KEY", "fixture-encryption-passphrase");
    let directory = crate::core::tests::canonical_tempdir().unwrap();
    environment.set(
        "BURIN_CREDENTIAL_STORE_PATH",
        directory.path().join("credentials.json"),
    );
    let (transport, mut frames) = ChannelTransport::for_test();
    let mut app = private_app(directory.path());
    app.session_inputs = std::sync::Arc::new(SessionInputManager::new(
        None,
        Some(directory.path().join("credentials.json")),
    ));
    let spec = SessionInputManager::spec(
        "KEY".into(),
        InputKind::Secret,
        InputRetention::Saved,
        Vec::new(),
        0,
    )
    .unwrap();
    app.session_inputs
        .put(spec, "saved-grant-canary".into(), false, 0)
        .unwrap();
    app.session_inputs.reset();
    if wrong_kind {
        assert!(run_command(&mut app, &transport, "/variables use KEY").is_err());
        assert!(app.session_inputs.list(0).is_empty());
        assert!(frames.try_recv().is_err());
    } else {
        app.active_prompt_id = Some(7);
        run_command(&mut app, &transport, "/secrets use KEY").unwrap();
        assert_eq!(
            frames.try_recv().unwrap()["method"],
            burin_tui_protocol::method::SESSION_CANCEL
        );
        assert_eq!(
            frames.try_recv().unwrap()["method"],
            burin_tui_protocol::method::SESSION_INPUTS
        );
        assert!(!app.turn_in_flight());
        assert_eq!(app.session_inputs.list(0)[0].spec.kind, InputKind::Secret);
    }
}

#[test]
fn quitting_revokes_grants_even_when_the_addition_is_still_pending() {
    let directory = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, mut frames) = ChannelTransport::for_test();
    let mut app = private_app(directory.path());
    run_command(
        &mut app,
        &transport,
        "/secrets add SERVICE_KEY --session --keep-clipboard",
    )
    .unwrap();
    app.composer.insert_str("quit-private-canary");
    submit_prompt(&mut app, &transport).unwrap();
    let addition = frames.try_recv().unwrap();
    assert_eq!(
        addition["method"],
        burin_tui_protocol::method::SESSION_INPUTS
    );
    app.request_quit(&transport);
    let mut revocation = None;
    while let Ok(frame) = frames.try_recv() {
        if frame["method"] == burin_tui_protocol::method::SESSION_INPUTS {
            revocation = Some(frame);
        }
    }
    let revocation =
        revocation.expect("quitting must revoke this window's grants on the existing transport");
    assert_eq!(revocation["params"]["sessionId"], "s1");
    assert_eq!(
        revocation["params"]["command"]["snapshot"]["inputs"],
        json!([])
    );
    assert!(app.session_inputs.list(0).is_empty());
    assert!(app.should_quit);
}

#[tokio::test]
async fn quitting_waits_for_the_revocation_acknowledgment() {
    let directory = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = private_app(directory.path());
    run_command(&mut app, &transport, "/variables add REGION --session").unwrap();
    app.composer.insert_str("west");
    submit_prompt(&mut app, &transport).unwrap();
    let addition = requests.try_recv().unwrap();
    app.request_quit(&transport);
    let revocation = std::iter::from_fn(|| requests.try_recv().ok())
        .find(|frame| frame["method"] == burin_tui_protocol::method::SESSION_INPUTS)
        .unwrap();
    let (responses, mut frames) = tokio::sync::mpsc::unbounded_channel();
    responses
        .send(json!({"jsonrpc":"2.0", "id":addition["id"], "result":{"applied":true}}).to_string())
        .unwrap();
    let waiting = app.wait_for_session_input_sync(&mut frames);
    tokio::pin!(waiting);
    assert!(
        tokio::time::timeout(std::time::Duration::from_millis(10), &mut waiting)
            .await
            .is_err(),
        "An acknowledgment of the old addition must not finish the close"
    );
    responses
        .send(
            json!({"jsonrpc":"2.0", "id":revocation["id"], "result":{"applied":true}}).to_string(),
        )
        .unwrap();
    waiting.await.unwrap();
}

#[test]
fn switching_sessions_requires_revocation_and_recovers_after_rejection() {
    let directory = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, mut frames) = ChannelTransport::for_test();
    let mut app = private_app(directory.path());
    app.session_load_supported = true;
    run_command(&mut app, &transport, "/variables add REGION --session").unwrap();
    app.composer.insert_str("west");
    submit_prompt(&mut app, &transport).unwrap();
    let addition = frames.try_recv().unwrap();
    run_command(
        &mut app,
        &transport,
        "/secrets add DRAFT_KEY --session --keep-clipboard",
    )
    .unwrap();
    app.composer.insert_str("unsubmitted-switch-canary");
    app.request_session_load(&transport, "s2", "Another session")
        .unwrap();
    assert!(app.pending_credential_entry.is_none());
    assert!(app.composer.is_empty());
    let revocation = frames.try_recv().unwrap();
    assert_eq!(
        revocation["method"],
        burin_tui_protocol::method::SESSION_INPUTS
    );
    assert_eq!(revocation["params"]["sessionId"], "s1");
    assert_eq!(
        revocation["params"]["command"]["snapshot"]["inputs"],
        json!([])
    );
    assert!(
        frames.try_recv().is_err(),
        "Loading must wait for revocation"
    );
    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: addition["id"].clone(),
            result: json!({"applied":true}),
        },
    );
    app.request_queued_session_load(&transport).unwrap();
    assert!(frames.try_recv().is_err());
    apply_render_event(
        &mut app,
        &RenderEvent::Error {
            id: revocation["id"].clone(),
            code: -32603,
            message: "Unavailable".into(),
            data: None,
        },
    );
    app.request_queued_session_load(&transport).unwrap();
    assert!(
        frames.try_recv().is_err(),
        "A rejected revocation must keep the old session active"
    );
    assert_eq!(app.session_id.as_deref(), Some("s1"));
    run_command(&mut app, &transport, "/secrets retry").unwrap();
    let retry = frames.try_recv().unwrap();
    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: retry["id"].clone(),
            result: json!({"applied":true}),
        },
    );
    app.composer.insert_str("Use the selected session");
    submit_prompt_without_checkpoint(&mut app, &transport).unwrap();
    assert_eq!(app.queued_prompts.len(), 1);
    assert!(!app.request_queued_prompt_delivery(&transport).unwrap());
    assert!(
        frames.try_recv().is_err(),
        "A queued message must not run in the old session"
    );
    app.request_queued_session_load(&transport).unwrap();
    let load = frames.try_recv().unwrap();
    assert_eq!(load["method"], burin_tui_protocol::method::SESSION_LOAD);
    assert_eq!(load["params"]["sessionId"], "s2");
    assert!(app.session_inputs.list(0).is_empty());
}
