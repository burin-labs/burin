use super::*;

// ---- Prompt input history (#4051) ---------------------------------------

fn seed_history(app: &mut App, entries: &[&str]) {
    app.input_history = burin_tui_util::input_history::InputHistory::from_entries(
        entries.iter().map(|s| s.to_string()).collect(),
    );
}

#[test]
fn up_on_empty_composer_recalls_history_newest_first() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    seed_history(&mut app, &["first prompt", "second prompt", "third prompt"]);
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);

    // Up on an empty composer recalls the most recent prompt.
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Up)),
        Action::HistoryRecallPrev
    );
    apply_action(&mut app, &transport, Action::HistoryRecallPrev).expect("recall prev");
    assert_eq!(app.composer.text(), "third prompt");

    // Up again steps to the previous (older) prompt.
    apply_action(&mut app, &transport, Action::HistoryRecallPrev).expect("recall prev");
    assert_eq!(app.composer.text(), "second prompt");

    // Down steps back toward newer prompts.
    apply_action(&mut app, &transport, Action::HistoryRecallNext).expect("recall next");
    assert_eq!(app.composer.text(), "third prompt");

    // Down past the newest entry restores the (empty) live draft.
    apply_action(&mut app, &transport, Action::HistoryRecallNext).expect("recall next");
    assert_eq!(app.composer.text(), "");
    assert!(app.history_recall_cursor.is_none());
}

#[test]
fn up_with_empty_history_hints_instead_of_no_oping() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    // Force an empty history (fresh project / first-ever launch). `App::new`
    // may load a real project-local history from the test's working directory,
    // so seed an explicit empty one rather than assuming it starts empty.
    seed_history(&mut app, &[]);
    assert!(app.input_history.is_empty());

    apply_action(&mut app, &transport, Action::HistoryRecallPrev).expect("recall prev");

    // The composer is untouched and a subtle hint explains the empty history.
    assert_eq!(app.composer.text(), "");
    assert!(app.history_recall_cursor.is_none());
    assert!(app
        .notice_text()
        .expect("empty-history hint")
        .contains("No prompt history yet"));
}

#[test]
fn typing_draft_then_up_preserves_the_draft_for_return() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("history-draft-session".into());
    seed_history(&mut app, &["old prompt"]);

    // Author a fresh draft.
    for ch in "my draft".chars() {
        apply_action(&mut app, &transport, Action::Insert(ch)).expect("insert");
    }
    assert_eq!(app.composer.text(), "my draft");
    app.composer
        .attach_image("image/png", "QUJD", 3, "clipboard");
    app.composer.move_left();
    let caret = app.composer.cursor();

    // Up saves the draft and recalls the history entry.
    apply_action(&mut app, &transport, Action::HistoryRecallPrev).expect("recall prev");
    assert_eq!(app.composer.text(), "old prompt");

    // Down past the newest restores the saved draft.
    apply_action(&mut app, &transport, Action::HistoryRecallNext).expect("recall next");
    assert_eq!(app.composer.text(), "my draft");
    let restored_caret = app.composer.cursor();
    apply_action(&mut app, &transport, Action::Submit).expect("submit restored draft");
    settle_pending_checkpoint_submission(&mut app, &transport).expect("checkpoint settles");
    let frame = req_rx.try_recv().expect("prompt request");
    let prompt = frame["params"]["prompt"].as_array().expect("prompt blocks");
    assert_eq!(prompt.len(), 2);
    assert_eq!(prompt[1]["data"], json!("QUJD"));
    assert_eq!(restored_caret, caret);
}

#[test]
fn up_within_multiline_draft_moves_caret_not_history() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    seed_history(&mut app, &["old prompt"]);
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);

    // Build a two-line draft; the caret ends on the last (second) row.
    apply_action(&mut app, &transport, Action::Insert('a')).expect("insert");
    apply_action(&mut app, &transport, Action::Edit(EditOp::Newline)).expect("newline");
    apply_action(&mut app, &transport, Action::Insert('b')).expect("insert");
    assert_eq!(app.composer.cursor().0, 1);

    // Up from a non-first row moves the caret rather than recalling history.
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Up)),
        Action::Edit(EditOp::Up)
    );
    // Down from the last row still recalls (shell semantics).
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Down)),
        Action::HistoryRecallNext
    );
}

#[test]
fn ctrl_r_opens_prompt_history_search_and_enter_fills_composer() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    seed_history(&mut app, &["run the tests", "fix the parser", "add a test"]);
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);

    // Ctrl+R opens the reverse-search overlay.
    assert_eq!(
        resolve_key(&app, &mut resolver, ctrl(KeyCode::Char('r'))),
        Action::OpenOverlay(Overlay::PromptHistorySearch)
    );
    apply_action(
        &mut app,
        &transport,
        Action::OpenOverlay(Overlay::PromptHistorySearch),
    )
    .expect("open search");
    assert_eq!(app.ui.overlay(), Overlay::PromptHistorySearch);
    assert!(app.picker.is_none());
    // The snapshot is newest-first.
    assert_eq!(
        app.overlay_data
            .prompt_history_search
            .entries
            .first()
            .map(String::as_str),
        Some("add a test")
    );

    // While the overlay owns focus, typing edits the query (case-insensitive).
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Char('T'))),
        Action::PromptHistorySearchQueryChar('T')
    );
    for ch in "test".chars() {
        apply_action(
            &mut app,
            &transport,
            Action::PromptHistorySearchQueryChar(ch),
        )
        .expect("type query");
    }
    assert_eq!(app.overlay_data.prompt_history_search.query, "test");

    // Enter fills the composer with the selected (newest) match and closes.
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Enter)),
        Action::PromptHistorySearchAccept
    );
    apply_action(&mut app, &transport, Action::PromptHistorySearchAccept).expect("accept");
    assert_eq!(app.ui.overlay(), Overlay::None);
    assert_eq!(app.composer.text(), "add a test");
}

#[test]
fn prompt_history_search_esc_dismisses_without_filling_composer() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    seed_history(&mut app, &["prior prompt"]);
    app.open_overlay(Overlay::PromptHistorySearch);
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);

    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Esc)),
        Action::ModalDismiss
    );
    apply_action(&mut app, &transport, Action::ModalDismiss).expect("dismiss");
    assert_eq!(app.ui.overlay(), Overlay::None);
    assert_eq!(app.composer.text(), "");
}
