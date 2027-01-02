use super::super::actions::{
    command_to_action, confirm_modal, cycle_mode, settle_pending_checkpoint_submission,
    submit_prompt,
};
use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_engine::RenderEvent;
use burin_tui_input::{ChordResolver, KeyChord, KeyMap, KeybindingEntry};
use burin_tui_render::{ApprovalRequest, RenderConfig};
use burin_tui_state::{AgentMode, AgentStatus, MessageRole, Overlay, SpendLimits, ToolStatus};
use burin_tui_widgets::{ListPicker, PickerItem};
use ratatui::backend::TestBackend;
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use ratatui::Terminal;
use serde_json::{json, Value};

mod file_mention;
mod history;
mod session_picker;

#[test]
fn tool_call_lifecycle_updates_store_and_usage() {
    let mut app = App::new();
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCall {
            session_id: "s1".into(),
            tool_call_id: "t1".into(),
            tool_name: "run".into(),
            raw_input: None,
        },
    );
    assert_eq!(app.timeline.tool_call("t1").unwrap().name, "run");
    assert_eq!(
        app.timeline.tool_call("t1").unwrap().status,
        ToolStatus::Running
    );

    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "t1".into(),
            tool_name: None,
            status: "completed".into(),
            raw_input: None,
            raw_output: None,
            error_category: None,
            mutation_status: None,
        },
    );
    assert_eq!(app.timeline.tool_call("t1").unwrap().status, ToolStatus::Ok);
    assert_eq!(app.runtime.usage().tool_calls, 1);
}

#[test]
fn thought_chunk_does_not_enter_transcript() {
    let mut app = App::new();
    apply_render_event(
        &mut app,
        &RenderEvent::AgentThoughtChunk {
            session_id: "s1".into(),
            text: "thinking...".into(),
        },
    );
    assert!(!app.timeline.is_streaming());
    assert!(app.timeline.is_empty());
}

#[test]
fn typing_a_char_inserts() {
    let app = App::new();
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Char('a'))),
        Action::Insert('a')
    );
}

#[test]
fn enter_submits() {
    let app = App::new();
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Enter)),
        Action::Submit
    );
}

#[test]
fn ctrl_c_quits() {
    let app = App::new();
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    assert_eq!(
        resolve_key(&app, &mut resolver, ctrl(KeyCode::Char('c'))),
        Action::Quit
    );
}

#[test]
fn shift_tab_cycles_mode() {
    let app = App::new();
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    // Terminals send Shift+Tab as `BackTab` (legacy `CSI Z` and CSI-u alike).
    let shift_tab = KeyEvent::new(KeyCode::BackTab, KeyModifiers::SHIFT);
    assert_eq!(
        resolve_key(&app, &mut resolver, shift_tab),
        Action::CycleMode
    );
}

#[test]
fn overlay_keybindings_open_real_overlays() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);

    assert_eq!(
        resolve_key(&app, &mut resolver, ctrl(KeyCode::Char('i'))),
        Action::OpenOverlay(Overlay::SessionOverview)
    );
    apply_action(
        &mut app,
        &transport,
        Action::OpenOverlay(Overlay::SessionOverview),
    )
    .expect("open overview");
    assert_eq!(app.ui.overlay(), Overlay::SessionOverview);
    assert!(app.picker.is_none());

    app.close_overlay();
    assert_eq!(
        resolve_key(&app, &mut resolver, ctrl(KeyCode::Char('f'))),
        Action::OpenOverlay(Overlay::TranscriptSearch)
    );
    apply_action(
        &mut app,
        &transport,
        Action::OpenOverlay(Overlay::TranscriptSearch),
    )
    .expect("open search");
    assert_eq!(app.ui.overlay(), Overlay::TranscriptSearch);
    assert!(app.picker.is_none());

    app.close_overlay();
    assert_eq!(
        resolve_key(&app, &mut resolver, ctrl(KeyCode::Char('k'))),
        Action::OpenOverlay(Overlay::FeedbackModal)
    );
    apply_action(
        &mut app,
        &transport,
        Action::OpenOverlay(Overlay::FeedbackModal),
    )
    .expect("open feedback");
    assert_eq!(app.ui.overlay(), Overlay::FeedbackModal);
    assert!(app.picker.is_none());
}

#[test]
fn non_picker_overlays_own_focus_without_mutating_composer() {
    let overlays = [
        Overlay::Timeline,
        Overlay::Changelog,
        Overlay::Stats,
        Overlay::SessionOverview,
        Overlay::Debug,
        Overlay::Subagents,
        Overlay::Channels,
        Overlay::Prompts,
        Overlay::SkillCatalog,
        Overlay::FeedbackModal,
    ];
    let map = KeyMap::defaults();

    for overlay in overlays {
        let (transport, _req_rx) = ChannelTransport::for_test();
        let mut app = App::new();
        app.composer.insert_str("draft prompt");
        if overlay == Overlay::Subagents {
            app.ui.set_overlay(overlay);
        } else {
            app.open_overlay(overlay);
        }
        let mut resolver = ChordResolver::new(&map);

        assert_eq!(
            resolve_key(&app, &mut resolver, press(KeyCode::Char('x'))),
            Action::Ignore,
            "{overlay:?} should consume ordinary text input"
        );
        apply_action(&mut app, &transport, Action::Ignore).expect("ignore");
        assert_eq!(app.composer.text(), "draft prompt", "{overlay:?}");

        assert_eq!(
            resolve_key(&app, &mut resolver, press(KeyCode::Up)),
            Action::ModalUp,
            "{overlay:?}"
        );
        assert_eq!(
            resolve_key(&app, &mut resolver, press(KeyCode::Down)),
            Action::ModalDown,
            "{overlay:?}"
        );
        assert_eq!(app.composer.text(), "draft prompt", "{overlay:?}");

        assert_eq!(
            resolve_key(&app, &mut resolver, press(KeyCode::Char('q'))),
            Action::ModalDismiss,
            "{overlay:?} should close on q"
        );
        apply_action(&mut app, &transport, Action::ModalDismiss).expect("dismiss");
        assert_eq!(app.ui.overlay(), Overlay::None, "{overlay:?}");
        assert_eq!(app.composer.text(), "draft prompt", "{overlay:?}");
    }
}

#[test]
fn transcript_search_enter_jumps_to_selected_turn() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_canonical_session(
        dir.path(),
        "search-session",
        "Search",
        "2026-07-31T00:00:00Z",
    );
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("search-session".to_string());
    app.visible_turns = 1;
    for index in 0..5 {
        let turn = format!("turn {index}");
        let answer = format!("answer {index}");
        append_canonical_message(dir.path(), "search-session", "user", &turn);
        append_canonical_message(dir.path(), "search-session", "assistant", &answer);
        app.timeline.append_message(MessageRole::User, turn);
        app.timeline.append_message(MessageRole::Assistant, answer);
    }
    app.open_overlay(Overlay::TranscriptSearch);
    app.overlay_data.transcript_search.query = "turn 1".to_string();

    apply_action(&mut app, &transport, Action::TranscriptSearchJump).expect("jump");

    assert_eq!(app.ui.overlay(), Overlay::None);
    assert_eq!(app.scroll, 0);
    assert_eq!(app.visible_turns, 4);
    assert!(app
        .notice_text()
        .expect("jump notice")
        // write_canonical_session now seeds a user message so unused-sibling
        // hiding treats the fixture as a real conversation. That extra event
        // makes "turn 1" row #004 instead of #003.
        .contains("Jumped to transcript row #004"));
}

#[test]
fn backspace_edits() {
    let app = App::new();
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Backspace)),
        Action::Edit(EditOp::Backspace)
    );
}

#[test]
fn prompt_undo_redo_keybindings_edit_composer_history() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.composer.insert_str("hello");
    app.composer.insert_char('!');
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);

    let undo = resolve_key(&app, &mut resolver, ctrl(KeyCode::Char('z')));
    assert_eq!(undo, Action::Edit(EditOp::Undo));
    apply_action(&mut app, &transport, undo).expect("undo");
    assert_eq!(app.composer.text(), "hello");

    let redo = resolve_key(&app, &mut resolver, ctrl(KeyCode::Char('y')));
    assert_eq!(redo, Action::Edit(EditOp::Redo));
    apply_action(&mut app, &transport, redo).expect("redo");
    assert_eq!(app.composer.text(), "hello!");
}

#[test]
fn readline_keys_edit_the_composer() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.composer.insert_str("foo bar baz");
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);

    // Ctrl+W deletes the trailing word.
    let ctrl_w = resolve_key(&app, &mut resolver, ctrl(KeyCode::Char('w')));
    assert_eq!(ctrl_w, Action::Edit(EditOp::DeleteWordBefore));
    apply_action(&mut app, &transport, ctrl_w).expect("ctrl+w");
    assert_eq!(app.composer.text(), "foo bar ");

    // Alt+Backspace is the same word-erase.
    let alt_bs = resolve_key(
        &app,
        &mut resolver,
        KeyEvent::new(KeyCode::Backspace, KeyModifiers::ALT),
    );
    assert_eq!(alt_bs, Action::Edit(EditOp::DeleteWordBefore));
    apply_action(&mut app, &transport, alt_bs).expect("alt+backspace");
    assert_eq!(app.composer.text(), "foo ");

    // Ctrl+A / Ctrl+E jump to line start / end.
    let ctrl_a = resolve_key(&app, &mut resolver, ctrl(KeyCode::Char('a')));
    assert_eq!(ctrl_a, Action::Edit(EditOp::Home));
    apply_action(&mut app, &transport, ctrl_a).expect("ctrl+a");
    assert_eq!(app.composer.cursor(), (0, 0));

    let ctrl_e = resolve_key(&app, &mut resolver, ctrl(KeyCode::Char('e')));
    assert_eq!(ctrl_e, Action::Edit(EditOp::End));
    apply_action(&mut app, &transport, ctrl_e).expect("ctrl+e");
    assert_eq!(app.composer.cursor(), (0, 4));

    // Ctrl+U kills from the line start to the caret.
    let ctrl_u = resolve_key(&app, &mut resolver, ctrl(KeyCode::Char('u')));
    assert_eq!(ctrl_u, Action::Edit(EditOp::DeleteToLineStart));
    apply_action(&mut app, &transport, ctrl_u).expect("ctrl+u");
    assert_eq!(app.composer.text(), "");
}

#[test]
fn option_word_navigation_moves_the_caret_by_words() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.composer.insert_str("foo bar baz");
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);

    let alt = |code| KeyEvent::new(code, KeyModifiers::ALT);

    // Caret starts at end (col 11). Option+Left (Alt+Left) jumps back a word.
    let alt_left = resolve_key(&app, &mut resolver, alt(KeyCode::Left));
    assert_eq!(alt_left, Action::Edit(EditOp::WordLeft));
    apply_action(&mut app, &transport, alt_left).expect("alt+left");
    assert_eq!(app.composer.cursor(), (0, 8)); // start of "baz"

    // iTerm2 sends Option+Left as the readline meta chord Alt+b (ESC-b).
    let alt_b = resolve_key(&app, &mut resolver, alt(KeyCode::Char('b')));
    assert_eq!(alt_b, Action::Edit(EditOp::WordLeft));
    apply_action(&mut app, &transport, alt_b).expect("alt+b");
    assert_eq!(app.composer.cursor(), (0, 4)); // start of "bar"

    // Option+Right (Alt+Right) and Alt+f (ESC-f) jump forward a word.
    let alt_right = resolve_key(&app, &mut resolver, alt(KeyCode::Right));
    assert_eq!(alt_right, Action::Edit(EditOp::WordRight));
    apply_action(&mut app, &transport, alt_right).expect("alt+right");
    assert_eq!(app.composer.cursor(), (0, 8)); // start of "baz"

    let alt_f = resolve_key(&app, &mut resolver, alt(KeyCode::Char('f')));
    assert_eq!(alt_f, Action::Edit(EditOp::WordRight));
    apply_action(&mut app, &transport, alt_f).expect("alt+f");
    assert_eq!(app.composer.cursor(), (0, 11)); // end of "baz"
}

/// Regression for the shift+letter bug: crossterm delivers Shift+R as the
/// uppercase char (legacy: with the SHIFT bit; Kitty: without it). Either
/// way the declared `shift+r` binding must resolve to a Command rather than
/// falling through to a raw text insert. `KeyChord::from_event` normalizes
/// the event so the lookup matches the parsed binding.
#[test]
fn shift_letter_resolves_to_a_command() {
    let map = KeyMap::with_user_entries(&[KeybindingEntry {
        key: "shift+r".to_string(),
        command: "tui.exit".to_string(),
        when: None,
    }]);
    // Assert the keymap matches both delivery shapes after normalization, not a
    // raw insert.
    let legacy = KeyEvent::new(KeyCode::Char('R'), KeyModifiers::SHIFT);
    let kitty = KeyEvent::new(KeyCode::Char('R'), KeyModifiers::NONE);
    for event in [legacy, kitty] {
        let chord = KeyChord::from_event(event);
        assert_eq!(
            map.command_for_key(&chord),
            Some("tui.exit"),
            "shift+r should resolve to its binding for event {event:?}"
        );
    }
}

#[test]
fn cycle_mode_wraps() {
    let mut app = App::new();
    assert_eq!(app.runtime.mode(), AgentMode::Agent);
    cycle_mode(&mut app);
    assert_eq!(app.runtime.mode(), AgentMode::Plan);
    cycle_mode(&mut app);
    cycle_mode(&mut app);
    assert_eq!(app.runtime.mode(), AgentMode::Architect);
    cycle_mode(&mut app);
    assert_eq!(app.runtime.mode(), AgentMode::Agent);
}

#[test]
fn bracketed_paste_coalesces_and_submits_full_payload() {
    let _guard = EnvGuard::new(&["BURIN_TUI_LARGE_PASTE_THRESHOLD_LINES"]);
    std::env::set_var("BURIN_TUI_LARGE_PASTE_THRESHOLD_LINES", "2");
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".to_string());

    let pasted = "alpha\nbeta\ngamma";
    apply_action(&mut app, &transport, Action::Paste(pasted.to_string())).expect("paste");
    assert_eq!(app.composer.pastes().len(), 1);
    let chip = app.composer.pastes().last().expect("paste chip");
    assert_eq!(app.composer.text(), chip.label());

    #[cfg(unix)]
    edit_composer_externally(&mut app, &transport);

    apply_action(&mut app, &transport, Action::Submit).expect("submit");
    settle_pending_checkpoint_submission(&mut app, &transport).expect("checkpoint settles");
    let frame = req_rx.try_recv().expect("prompt request");
    assert_eq!(frame["method"], json!("session/prompt"));
    let prompt = frame["params"]["prompt"].as_array().expect("prompt blocks");
    assert_eq!(prompt.len(), 2);
    assert_eq!(prompt[1]["type"], json!("resource"));
    assert_eq!(prompt[1]["resource"]["text"], json!(pasted));
}

#[cfg(unix)]
fn edit_composer_externally(app: &mut App, transport: &ChannelTransport) {
    let guard = EnvGuard::new(&["VISUAL", "EDITOR"]);
    let directory = tempfile::Builder::new()
        .prefix("external editor ")
        .tempdir()
        .unwrap();
    let edited = directory.path().join("edited.md");
    std::fs::write(
        &edited,
        format!("{}\nedited externally", app.composer.text()),
    )
    .unwrap();
    guard.set("VISUAL", format!("/bin/cp '{}'", edited.display()));
    guard.set("EDITOR", "missing-editor-negative-control");
    apply_action(app, transport, Action::LaunchEditor).expect("external editor");
    assert!(app.composer.text().ends_with("edited externally"));
}

// ---- slash-command dispatch via the app's CommandContext --------------
//
// These drive the real `burin_tui_commands::dispatch` through
// `AppCommandContext` (the production seam) and assert the mutation landed
// on the real stores — no mock context, the actual app impl. A real (but
// engine-idle) `ChannelTransport` backs the ACP-sender path; `request`
// only enqueues a frame, so no live model is needed.

#[test]
fn ctrl_d_resolves_to_toggle_debug_and_opens_overlay() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    assert!(!app.ui.debug_enabled());
    assert_eq!(app.ui.overlay(), Overlay::None);

    // With the `/report` overlay open, Ctrl+D expands its details and leaves
    // the debug surface alone.
    app.open_support_report("");
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    let action = resolve_key(&app, &mut resolver, ctrl(KeyCode::Char('d')));
    assert_eq!(
        action,
        Action::SupportReport(SupportReportKey::ToggleDetails)
    );
    super::actions::apply_action(&mut app, &transport, action).expect("toggle details");
    assert!(app.overlay_data.support_report.details_open);
    assert!(!app.ui.debug_enabled());
    assert_eq!(app.ui.overlay(), Overlay::SupportReport);
    app.ui.close_overlay();

    assert_eq!(
        command_to_action(&app, "tui.toggleDebug", press(KeyCode::Char('d'))),
        Action::ToggleDebug
    );
    super::actions::apply_action(&mut app, &transport, Action::ToggleDebug).expect("toggle debug");
    assert!(app.ui.debug_enabled());
    assert_eq!(app.ui.overlay(), Overlay::Debug);
    let notice = app.notice_text().expect("debug notice");
    assert!(notice.contains("Debug surface enabled"), "{notice}");
}

#[test]
fn ctrl_o_resolves_to_copy_last_assistant_message() {
    let _guard = EnvGuard::new(&["BURIN_TEST_CLIPBOARD_OUTPUT"]);
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let copied_path = install_fake_clipboard(root.path());

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    let message_id = app
        .timeline
        .append_message(MessageRole::Assistant, "keybinding answer");

    assert_eq!(
        command_to_action(
            &app,
            "tui.copyLastAssistantMessage",
            press(KeyCode::Char('o'))
        ),
        Action::CopyLastAssistantMessage
    );
    super::actions::apply_action(&mut app, &transport, Action::CopyLastAssistantMessage)
        .expect("copy last assistant");
    let copied = std::fs::read_to_string(copied_path).expect("copied message");
    assert_eq!(copied, "keybinding answer");
    let notice = app.notice_text().expect("copy notice");
    assert!(notice.contains(&message_id), "{notice}");
}

#[test]
fn ctrl_o_with_no_assistant_message_reports_loudly() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    super::actions::apply_action(&mut app, &transport, Action::CopyLastAssistantMessage)
        .expect("copy with empty transcript");
    let notice = app.notice_text().expect("empty copy notice");
    assert!(
        notice.contains("No assistant message to copy yet."),
        "{notice}"
    );
}

#[test]
fn model_picker_uses_catalog_fixture_and_pins_selection() {
    let _guard = EnvGuard::new(&[
        "BURIN_PROVIDER_CATALOG_PATH",
        "BURIN_PROVIDER_CATALOG",
        "BURIN_PIPELINE_DIR",
        "BURIN_PIPELINE",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_provider_catalog(
        dir.path(),
        json!({
            "providers": [
                {
                    "id": "fixture",
                    "display_name": "Fixture Local",
                    "classification": "local",
                    "auth": { "required": false, "env": [] }
                }
            ],
            "models": [
                {
                    "id": "fixture-fast-2026",
                    "name": "Fixture Fast",
                    "provider": "fixture",
                    "context_window": 128000,
                    "tier": "small"
                }
            ],
            "aliases": [
                { "name": "fixture-fast", "model_id": "fixture-fast-2026", "provider": "fixture" }
            ]
        }),
    );

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".to_string());
    app.open_overlay(Overlay::ModelPicker);
    let picker = app.model_picker.as_mut().expect("model picker");
    picker.landing_mut().set_query("fixture");
    let selected = picker.landing().selected().expect("fixture row");
    assert_eq!(selected.id, "model/fixture-fast");
    assert!(selected
        .detail
        .as_deref()
        .expect("detail")
        .contains("Fixture Fast"));

    apply_action(&mut app, &transport, Action::ModalConfirm).expect("confirm");
    let frame = req_rx.try_recv().expect("model pin request");
    assert_eq!(frame["method"], json!("session/set_config_option"));
    assert_eq!(frame["params"]["sessionId"], json!("sess-1"));
    assert_eq!(frame["params"]["configId"], json!("model"));
    assert_eq!(frame["params"]["value"], json!("fixture:fixture-fast-2026"));
    assert!(std::env::var("HARN_LLM_PROVIDER").is_err());
    assert!(app.handle_model_config_response(&frame["id"]));
    app.request_queued_model_config_change(&transport)
        .expect("send effort detach");
    let effort = req_rx.try_recv().expect("effort detach request");
    assert_eq!(effort["params"]["configId"], json!("thought_level"));
    assert_eq!(effort["params"]["value"], json!("@inherit"));
    assert!(app.handle_model_config_response(&effort["id"]));
    let selected = app.host_session_controls.selected_model();
    assert_eq!(selected.provider, "fixture");
    assert_eq!(selected.model, "fixture-fast-2026");
    assert!(std::env::var("HARN_LLM_PROVIDER").is_err());
    assert!(std::env::var("HARN_LLM_MODEL").is_err());
    assert!(app.notice_text().unwrap().contains("Model selected"));
}

#[test]
fn model_picker_preset_pins_model_then_explicit_thinking_level() {
    let _guard = EnvGuard::new(&[
        "BURIN_PROVIDER_CATALOG_PATH",
        "BURIN_PROVIDER_CATALOG",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_provider_catalog(
        dir.path(),
        json!({
            "schema_version": 5,
            "providers": [{
                "id": "fixture",
                "display_name": "Fixture Local",
                "classification": "local",
                "auth": { "required": false, "env": [] }
            }],
            "models": [{
                "id": "fixture-deep",
                "name": "Fixture Deep",
                "provider": "fixture",
                "context_window": 128000,
                "reasoning": { "effort_levels": ["high"] }
            }],
            "families": [{
                "id": "fixture-family",
                "label": "Fixture Family",
                "plain_description": "Choose thinking time.",
                "provider": "fixture",
                "model_id": "fixture-deep",
                "dimensions": [{
                    "key": "effort",
                    "label": "Thinking time",
                    "plain_description": "More time for harder work.",
                    "kind": "reasoning_effort",
                    "ordered_values": [{
                        "value": "high",
                        "label": "High",
                        "plain_description": "Deep reasoning.",
                        "relative_cost_hint": 4,
                        "relative_speed_hint": 2
                    }]
                }],
                "presets": [{
                    "id": "deep",
                    "label": "Deep",
                    "plain_blurb": "For difficult work.",
                    "coordinates": { "effort": "high" }
                }]
            }]
        }),
    );

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".to_string());
    app.open_overlay(Overlay::ModelPicker);

    apply_action(&mut app, &transport, Action::ModalConfirm).expect("confirm preset");
    let model = req_rx.try_recv().expect("model pin request");
    assert_eq!(model["params"]["configId"], json!("model"));
    assert_eq!(model["params"]["value"], json!("fixture:fixture-deep"));
    assert!(req_rx.try_recv().is_err(), "effort waits for model ACK");
    assert!(app.handle_model_config_response(&model["id"]));
    app.request_queued_model_config_change(&transport)
        .expect("send effort pin");
    let effort = req_rx.try_recv().expect("effort pin request");
    assert_eq!(effort["params"]["configId"], json!("thought_level"));
    assert_eq!(effort["params"]["value"], json!("high"));
    assert!(app.host_session_controls.selected_model().model.is_empty());
    assert!(app.handle_model_config_response(&effort["id"]));
    let selected = app.host_session_controls.selected_model();
    assert_eq!(selected.provider, "fixture");
    assert_eq!(selected.model, "fixture-deep");
    assert_eq!(selected.reasoning_effort, "high");
}

#[test]
fn model_picker_missing_provider_key_surfaces_notice_without_pin() {
    let _guard = EnvGuard::new(&[
        "BURIN_PROVIDER_CATALOG_PATH",
        "BURIN_PROVIDER_CATALOG",
        "BURIN_PIPELINE_DIR",
        "BURIN_PIPELINE",
        "BURIN_TEST_FIXTURE_API_KEY",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_provider_catalog(
        dir.path(),
        json!({
            "providers": [
                {
                    "id": "fixture",
                    "display_name": "Fixture Cloud",
                    "classification": "hosted",
                    "auth": { "required": true, "env": ["BURIN_TEST_FIXTURE_API_KEY"] }
                }
            ],
            "models": [
                {
                    "id": "fixture-hosted-2026",
                    "name": "Fixture Hosted",
                    "provider": "fixture",
                    "context_window": 128000,
                    "tier": "small"
                }
            ],
            "aliases": [
                { "name": "fixture-hosted", "model_id": "fixture-hosted-2026", "provider": "fixture" }
            ]
        }),
    );

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".to_string());
    app.open_overlay(Overlay::ModelPicker);
    app.model_picker
        .as_mut()
        .unwrap()
        .landing_mut()
        .set_query("hosted");

    apply_action(&mut app, &transport, Action::ModalConfirm).expect("confirm");
    assert!(req_rx.try_recv().is_err(), "no model pin request");
    assert!(std::env::var("HARN_LLM_PROVIDER").is_err());
    assert!(std::env::var("HARN_LLM_MODEL").is_err());
    assert!(app.notice_text().unwrap().contains("requires an API key"));
}

#[test]
fn mcp_catalog_response_populates_picker_and_enter_toggles_mcp_json() {
    let _guard = EnvGuard::new(&["HOME", "USERPROFILE", "BURIN_TUI_CONFIG_DIR"]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let config_dir = dir.path().join("home-burin");
    std::env::set_var("BURIN_TUI_CONFIG_DIR", &config_dir);
    std::fs::create_dir_all(&config_dir).unwrap();
    std::fs::write(config_dir.join("mcp.json"), r#"{"defaultEnabled":true}"#).unwrap();

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.open_overlay(Overlay::McpPicker);
    app.pending_mcp_catalog_request_id = Some(7);

    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(7),
            result: json!({
                "schemaVersion": 1,
                "defaultEnabled": true,
                "servers": [{
                    "name": "github",
                    "items": [{
                        "kind": "tool",
                        "name": "create_issue",
                        "title": "Create issue",
                        "description": "Create a GitHub issue",
                        "enabled": true
                    }]
                }]
            }),
        },
    );
    assert_eq!(app.mcp_picker_entries.len(), 1);
    let selected = app.picker.as_ref().unwrap().selected().unwrap();
    assert!(selected.label.contains("[on] github tool:Create issue"));

    apply_action(&mut app, &transport, Action::ModalConfirm).expect("toggle");
    let saved: Value =
        serde_json::from_str(&std::fs::read_to_string(config_dir.join("mcp.json")).unwrap())
            .unwrap();
    assert_eq!(saved["items"][0]["server"], json!("github"));
    assert_eq!(saved["items"][0]["kind"], json!("tool"));
    assert_eq!(saved["items"][0]["name"], json!("create_issue"));
    assert_eq!(saved["items"][0]["enabled"], json!(false));
    assert_eq!(
        app.ui.overlay(),
        Overlay::McpPicker,
        "toggle keeps picker open"
    );
    let frame = req_rx.try_recv().expect("refresh request");
    assert_eq!(frame["method"], json!("mcp/catalog"));
}

#[test]
fn submit_routes_slash_to_dispatch_not_prompt() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    for ch in "/theme light".chars() {
        app.composer.insert_char(ch);
    }
    submit_prompt(&mut app, &transport).expect("submit");
    // The slash command applied; no user bubble was appended, no turn ran.
    assert_eq!(app.theme, "light");
    assert_eq!(app.timeline.message_count(), 0);
    assert!(!app.is_turn_active());
    assert!(app.composer.is_empty());
}

#[test]
fn submit_routes_plain_text_to_prompt() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    for ch in "fix the bug".chars() {
        app.composer.insert_char(ch);
    }
    submit_prompt(&mut app, &transport).expect("submit");
    settle_pending_checkpoint_submission(&mut app, &transport).expect("checkpoint settles");
    // A plain prompt appends the user bubble + launches a turn.
    assert_eq!(app.timeline.messages().last().unwrap().text, "fix the bug");
    assert!(app.is_turn_active());
    assert_eq!(app.runtime.status(), AgentStatus::Running);
}

// ---- approval modal: decode -> render-request -> respond ---------------

#[test]
fn page_keys_move_through_an_open_list_by_a_page() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    for overlay in [Overlay::ModelPicker, Overlay::SessionsPicker] {
        let mut app = App::new();
        app.open_overlay(overlay);
        if overlay == Overlay::SessionsPicker {
            let rows = (0..30).map(|n| PickerItem::new(n.to_string(), format!("chat {n}")));
            app.picker = Some(ListPicker::new(rows.collect()));
        }
        let selected = |app: &App| match app.model_picker.as_ref() {
            Some(models) => models.landing().selected_index(),
            None => app.picker.as_ref().expect("list").selected_index(),
        };
        let start = selected(&app);
        for (code, moved) in [(KeyCode::PageDown, true), (KeyCode::PageUp, false)] {
            let action = resolve_key(&app, &mut resolver, press(code));
            apply_action(&mut app, &transport, action).expect("page");
            assert_eq!(selected(&app) > start + 1, moved, "{overlay:?} {code:?}");
        }
    }
}

#[test]
fn modal_active_routes_keys_to_overlay() {
    let mut app = App::new();
    app.open_overlay(Overlay::ModelPicker);
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    // A printable char filters the picker rather than typing into composer.
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Char('o'))),
        Action::PickerQueryChar('o')
    );
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Down)),
        Action::ModalDown
    );
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Esc)),
        Action::ModalDismiss
    );
}

#[test]
fn approval_modal_pages_detail_with_ctrl_pgup_pgdn() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    let detail = (1..=30)
        .map(|n| format!("+line {n}"))
        .collect::<Vec<_>>()
        .join("\n");
    park_approval(
        &mut app,
        ApprovalRequest::with_local_decision_options("hitl_s", "write", "write big.rs")
            .with_detail(detail),
        json!(1),
    );
    // The card is on screen before a key reaches it; the frame records the
    // body's wrapped rows, which is the range a page scrolls through.
    let model = app.view();
    let config = RenderConfig::resolve(false, model.theme, model.runtime.mode(), false);
    let mut terminal = Terminal::new(TestBackend::new(120, 50)).expect("test terminal");
    terminal
        .draw(|frame| {
            let _ = crate::view::draw(frame, &model, &config);
        })
        .expect("draw approval card");
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    // Ctrl+PgDn/PgUp page the detail body (not the transcript or options).
    assert_eq!(
        resolve_key(
            &app,
            &mut resolver,
            KeyEvent::new(KeyCode::PageDown, KeyModifiers::CONTROL),
        ),
        Action::ApprovalScrollDetail(10)
    );
    apply_action(&mut app, &transport, Action::ApprovalScrollDetail(10)).expect("scroll down");
    assert_eq!(app.approval.as_ref().unwrap().state.detail_scroll(), 10);
    // A second page clamps at max_scroll = 30 - 18 = 12, never past the body.
    apply_action(&mut app, &transport, Action::ApprovalScrollDetail(10)).expect("scroll down");
    assert_eq!(app.approval.as_ref().unwrap().state.detail_scroll(), 12);
    // Ctrl+PgUp scrolls back toward the top.
    assert_eq!(
        resolve_key(
            &app,
            &mut resolver,
            KeyEvent::new(KeyCode::PageUp, KeyModifiers::CONTROL),
        ),
        Action::ApprovalScrollDetail(-10)
    );
    apply_action(&mut app, &transport, Action::ApprovalScrollDetail(-10)).expect("scroll up");
    assert_eq!(app.approval.as_ref().unwrap().state.detail_scroll(), 2);
}

#[test]
fn esc_dismisses_overlay_via_apply_action() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.open_overlay(Overlay::ModelPicker);
    assert!(app.modal_active());
    apply_action(&mut app, &transport, Action::ModalDismiss).expect("dismiss");
    assert_eq!(app.ui.overlay(), Overlay::None);
    assert!(app.picker.is_none());
    assert!(app.model_picker.is_none());
}

#[test]
fn picker_query_char_filters_via_apply_action() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.open_overlay(Overlay::ModelPicker);
    apply_action(&mut app, &transport, Action::PickerQueryChar('o')).expect("filter");
    // The seeded model items include "claude-opus"/"gpt-4o"; "o" keeps a
    // non-empty filtered set and is recorded as the query.
    assert_eq!(app.model_picker.as_ref().unwrap().landing().query(), "o");
}

#[test]
fn esc_clears_composer_when_idle() {
    // No turn in flight: tui.cancel keeps its composer-clearing behavior.
    let mut app = App::new();
    app.composer.insert_char('h');
    assert!(!app.is_turn_active());
    assert_eq!(
        command_to_action(&app, "tui.cancel", press(KeyCode::Esc)),
        Action::ClearComposer
    );
}

#[test]
fn esc_when_idle_and_empty_counts_toward_the_rewind_chord() {
    let app = App::new();
    assert_eq!(
        command_to_action(&app, "tui.cancel", press(KeyCode::Esc)),
        Action::EscapeIdle
    );
}

#[test]
fn esc_dismisses_follow_ups_when_idle_and_empty() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.set_follow_up_suggestions(vec![FollowUpSuggestion {
        kind: FollowUpKind::FailedVerification,
        label: "Fix failing tests".to_string(),
        prompt: "Investigate the failing test.".to_string(),
        evidence: "cargo test failed".to_string(),
    }]);

    assert_eq!(
        command_to_action(&app, "tui.cancel", press(KeyCode::Esc)),
        Action::DismissFollowUps
    );
    apply_action(&mut app, &transport, Action::DismissFollowUps).expect("dismiss follow-ups");
    assert!(app.follow_up_suggestions.is_empty());
}

#[test]
fn alt_number_prefills_follow_up_without_submitting() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.set_follow_up_suggestions(vec![FollowUpSuggestion {
        kind: FollowUpKind::FailedVerification,
        label: "Fix failing tests".to_string(),
        prompt: "Investigate and rerun `cargo test -p parser`.".to_string(),
        evidence: "parses_nested_comments failed".to_string(),
    }]);
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);

    assert_eq!(
        resolve_key(
            &app,
            &mut resolver,
            KeyEvent::new(KeyCode::Char('1'), KeyModifiers::ALT)
        ),
        Action::AcceptFollowUp(0)
    );
    apply_action(&mut app, &transport, Action::AcceptFollowUp(0)).expect("accept follow-up");

    assert_eq!(
        app.composer.text(),
        "Investigate and rerun `cargo test -p parser`."
    );
    assert!(app.follow_up_suggestions.is_empty());
    assert!(app.active_prompt_id.is_none());
}

#[test]
fn esc_cancels_turn_when_active() {
    // A turn in flight: tui.cancel resolves to CancelTurn (interrupting the
    // turn wins over composer editing).
    let mut app = App::new();
    app.active_prompt_id = Some(42);
    app.composer.insert_char('x'); // even a non-empty composer yields cancel
    assert!(app.is_turn_active());
    assert_eq!(
        command_to_action(&app, "tui.cancel", press(KeyCode::Esc)),
        Action::CancelTurn
    );
}

/// Drive one successful `edit` tool call through the render-event seam so the
/// review pane stages its diff (the same path the live agent loop exercises).
fn stage_review_edit(app: &mut App, tool_call_id: &str, path: &str) {
    apply_render_event(
        app,
        &RenderEvent::ToolCall {
            session_id: "s1".into(),
            tool_call_id: tool_call_id.into(),
            tool_name: "edit".into(),
            raw_input: Some(json!({
                "path": path,
                "unified_diff": "@@ -1,1 +1,1 @@\n-a\n+b\n@@ -9,1 +9,1 @@\n-x\n+y"
            })),
        },
    );
    apply_render_event(
        app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: tool_call_id.into(),
            tool_name: None,
            status: "completed".into(),
            raw_input: None,
            raw_output: None,
            error_category: None,
            mutation_status: None,
        },
    );
}

#[test]
fn review_overlay_keys_navigate_and_mark_staged_edits() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    stage_review_edit(&mut app, "edit-1", "src/lib.rs");
    assert_eq!(app.overlay_data.review.staged_file_count(), 1);

    app.open_overlay(Overlay::Review);
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);

    // Hunk focus: Down moves, Space marks, `a` clears.
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Down)),
        Action::ReviewMoveHunk(1)
    );
    apply_action(&mut app, &transport, Action::ReviewMoveHunk(1)).expect("move hunk");
    assert_eq!(app.overlay_data.review.view.selected_hunk, 1);

    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Char(' '))),
        Action::ReviewToggleHunk
    );
    apply_action(&mut app, &transport, Action::ReviewToggleHunk).expect("toggle hunk");
    assert!(app.overlay_data.review.has_pending_discards());

    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Char('a'))),
        Action::ReviewAcceptAll
    );
    apply_action(&mut app, &transport, Action::ReviewAcceptAll).expect("accept all");
    assert!(!app.overlay_data.review.has_pending_discards());

    // `s` toggles the syntax-aware structural diff overlay (off by default).
    assert!(!app.overlay_data.review.view.structural);
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Char('s'))),
        Action::ReviewToggleStructural
    );
    apply_action(&mut app, &transport, Action::ReviewToggleStructural).expect("toggle structural");
    assert!(app.overlay_data.review.view.structural);
    apply_action(&mut app, &transport, Action::ReviewToggleStructural).expect("toggle structural");
    assert!(!app.overlay_data.review.view.structural);

    // File focus + scroll + close affordances resolve per the hint footer.
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Right)),
        Action::ReviewMoveFile(1)
    );
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Left)),
        Action::ReviewMoveFile(-1)
    );
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::PageDown)),
        Action::ReviewScroll(10)
    );
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Enter)),
        Action::ReviewApply
    );
    // Ordinary text never leaks into the composer while the pane owns focus.
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Char('x'))),
        Action::Ignore
    );
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Esc)),
        Action::ModalDismiss
    );
    apply_action(&mut app, &transport, Action::ModalDismiss).expect("dismiss");
    assert_eq!(app.ui.overlay(), Overlay::None);
    assert_eq!(
        app.overlay_data.review.staged_file_count(),
        1,
        "closing the overlay keeps the staged set for a later /review"
    );
}

#[test]
fn settings_overlay_toggles_notification_and_persists_to_config() {
    use crate::core::{SettingsFieldId, SettingsSection};

    let _guard = EnvGuard::new(&["HOME", "USERPROFILE", "BURIN_HOME"]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    std::env::set_var("BURIN_HOME", dir.path());
    let config_path = dir.path().join("config.json");

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.theme = "dark".to_string();

    app.open_overlay(Overlay::Settings);
    assert_eq!(app.ui.overlay(), Overlay::Settings);
    // The runtime mirror is seeded from live app state on open.
    assert_eq!(app.overlay_data.settings.runtime.theme, "dark");

    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);

    // Focus the Notifications section; its first row is the master enable.
    app.overlay_data
        .settings
        .focus_section(SettingsSection::Notifications);
    assert_eq!(
        app.overlay_data.settings.focused_id(),
        Some(SettingsFieldId::NotifEnabled)
    );
    assert!(!app.overlay_data.settings.notifications.enabled);

    // Simulate another process changing a disjoint leaf after this overlay
    // loaded. Persisting the focused field must merge into the fresh block,
    // not replace it with the pane's stale snapshot.
    burin_tui_util::notification_config::update_at_path(&config_path, |config| {
        config.channels.bell = true;
    })
    .expect("external notification update");
    assert!(!app.overlay_data.settings.notifications.channels.bell);

    // Space toggles the focused bool (off -> on) and persists immediately.
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Char(' '))),
        Action::SettingsToggle
    );
    apply_action(&mut app, &transport, Action::SettingsToggle).expect("toggle");
    assert!(app.overlay_data.settings.notifications.enabled);
    assert!(app.notification_config.enabled, "live copy stays in sync");
    assert!(
        burin_tui_util::notification_config::load_from_path(&config_path).enabled,
        "toggle persisted to ~/.burin/config.json"
    );
    assert!(
        app.overlay_data.settings.notifications.channels.bell,
        "overlay refreshes from the committed merged block"
    );
    assert!(
        burin_tui_util::notification_config::load_from_path(&config_path)
            .channels
            .bell,
        "disjoint external edit survives the focused-field update"
    );

    // Ordinary text never leaks into the composer; Esc closes.
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Char('z'))),
        Action::Ignore
    );
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Esc)),
        Action::ModalDismiss
    );
    apply_action(&mut app, &transport, Action::ModalDismiss).expect("dismiss");
    assert_eq!(app.ui.overlay(), Overlay::None);
}

#[test]
fn review_pane_drops_failed_edits_and_clears_on_new_prompt() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("s1".into());

    // A failed edit never stages.
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCall {
            session_id: "s1".into(),
            tool_call_id: "edit-bad".into(),
            tool_name: "edit".into(),
            raw_input: Some(json!({
                "path": "src/bad.rs",
                "unified_diff": "@@ -1,1 +1,1 @@\n-a\n+b"
            })),
        },
    );
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "edit-bad".into(),
            tool_name: None,
            status: "failed".into(),
            raw_input: None,
            raw_output: None,
            error_category: None,
            mutation_status: None,
        },
    );
    assert_eq!(app.overlay_data.review.staged_file_count(), 0);

    // A successful one stages; the next prompt opens a fresh review window.
    stage_review_edit(&mut app, "edit-ok", "src/ok.rs");
    assert_eq!(app.overlay_data.review.staged_file_count(), 1);
    app.composer.insert_str("next task");
    submit_prompt(&mut app, &transport).expect("submit");
    settle_pending_checkpoint_submission(&mut app, &transport).expect("checkpoint settles");
    assert_eq!(app.overlay_data.review.staged_file_count(), 0);
}

#[test]
fn finish_turn_notice_offers_review_when_edits_staged() {
    let mut app = App::new();
    stage_review_edit(&mut app, "edit-1", "src/lib.rs");
    app.active_prompt_id = Some(7);
    super::super::events::finish_turn(&mut app, super::super::events::TurnOutcome::Completed);
    assert_eq!(app.active_prompt_id, None);
    assert!(
        app.notice_text()
            .expect("review notice")
            .contains("/review to inspect"),
        "notice: {:?}",
        app.notice_text()
    );

    // No edits staged → no notice.
    let mut quiet = App::new();
    quiet.active_prompt_id = Some(8);
    super::super::events::finish_turn(&mut quiet, super::super::events::TurnOutcome::Completed);
    assert!(quiet.notice_text().is_none());
}

#[test]
fn failed_turn_discloses_edited_files_and_checkpoint_recovery() {
    let mut app = App::new();
    stage_review_edit(&mut app, "edit-1", "src/lib.rs");
    stage_review_edit(&mut app, "edit-2", "src/view.rs");
    app.overlay_data
        .review
        .set_run_checkpoint_id(Some("checkpoint-before-turn".to_string()));
    app.active_prompt_id = Some(7);

    super::super::events::finish_turn(
        &mut app,
        super::super::events::TurnOutcome::Failed {
            error: "provider disconnected".to_string(),
            terminal_class: burin_tui_session_core::TurnStopClass::GenericThrow,
        },
    );

    let status = app.notice_text().expect("failed-turn recovery status");
    assert_eq!(
        app.scroll,
        u16::MAX,
        "failed turn must reveal recovery tail"
    );
    assert!(status.contains("2 files"), "status: {status}");
    assert!(status.contains("/review"), "status: {status}");
    assert!(
        status.contains("/checkpoint revert checkpoint-before-turn"),
        "status: {status}"
    );

    let transcript_notice = app
        .timeline
        .items()
        .iter()
        .filter_map(|item| match &item.kind {
            burin_tui_state::TimelineKind::Notice(notice) => Some(notice.text.as_str()),
            _ => None,
        })
        .next_back()
        .expect("durable failed-turn recovery notice");
    assert!(
        transcript_notice.contains("- src/lib.rs"),
        "{transcript_notice}"
    );
    assert!(
        transcript_notice.contains("- src/view.rs"),
        "{transcript_notice}"
    );
    assert!(
        transcript_notice.contains("The changes are still in your working tree"),
        "{transcript_notice}"
    );
    assert!(
        transcript_notice.contains("preview an undoable whole-turn revert"),
        "{transcript_notice}"
    );

    // Paint the settled app at both a narrow and a wide terminal size. This is
    // the canonical TUI path after `finish_turn`: durable transcript detail plus
    // the sticky recovery status must remain visible through resize.
    for (width, height) in [(72, 26), (140, 30)] {
        let model = app.view();
        let config = RenderConfig::resolve(false, model.theme, model.runtime.mode(), false);
        let mut terminal = Terminal::new(TestBackend::new(width, height)).expect("test terminal");
        terminal
            .draw(|frame| {
                let _ = crate::view::draw(frame, &model, &config);
            })
            .expect("draw failed-turn recovery");
        let rendered = terminal.backend().to_string();
        for expected in [
            "src/lib.rs",
            "src/view.rs",
            "/review",
            "checkpoint-before-turn",
        ] {
            assert!(
                rendered.contains(expected),
                "{expected:?} missing at {width}x{height}:\n{rendered}"
            );
        }
    }
}

#[test]
fn opening_review_with_no_staged_edits_notices() {
    let mut app = App::new();
    app.open_overlay(Overlay::Review);
    assert_eq!(app.ui.overlay(), Overlay::Review);
    assert!(app
        .notice_text()
        .expect("empty review notice")
        .contains("No agent edits staged"));
}

#[test]
fn attached_image_submits_as_acp_image_block() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".to_string());
    app.image_input_supported = true;

    // Attach an image directly on the composer (the clipboard/file readers are
    // I/O-bound; this exercises the submit wiring those readers feed).
    app.composer
        .attach_image("image/png", "QUJD", 3, "clipboard");
    assert_eq!(app.composer.images().len(), 1);

    // Type a caption alongside the image.
    apply_action(&mut app, &transport, Action::Insert('h')).expect("type");
    apply_action(&mut app, &transport, Action::Insert('i')).expect("type");

    #[cfg(unix)]
    edit_composer_externally(&mut app, &transport);
    let caption = app.composer.text();

    apply_action(&mut app, &transport, Action::Submit).expect("submit");
    settle_pending_checkpoint_submission(&mut app, &transport).expect("checkpoint settles");

    let frame = req_rx.try_recv().expect("prompt request");
    assert_eq!(frame["method"], json!("session/prompt"));
    let prompt = frame["params"]["prompt"].as_array().expect("prompt blocks");
    // text block + image block.
    assert_eq!(prompt.len(), 2);
    assert_eq!(prompt[0]["type"], json!("text"));
    assert_eq!(prompt[0]["text"], json!(caption));
    assert_eq!(prompt[1]["type"], json!("image"));
    assert_eq!(prompt[1]["mimeType"], json!("image/png"));
    assert_eq!(prompt[1]["data"], json!("QUJD"));

    // Submit consumed the attachment.
    assert!(app.composer.images().is_empty());
}

#[test]
fn images_only_prompt_submits_without_caption() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".to_string());
    app.image_input_supported = true;

    app.composer
        .attach_image("image/jpeg", "Zm9v", 3, "shot.jpg");
    // No text typed at all.
    apply_action(&mut app, &transport, Action::Submit).expect("submit");
    settle_pending_checkpoint_submission(&mut app, &transport).expect("checkpoint settles");

    let frame = req_rx.try_recv().expect("prompt request");
    let prompt = frame["params"]["prompt"].as_array().expect("prompt blocks");
    assert_eq!(prompt.len(), 1);
    assert_eq!(prompt[0]["type"], json!("image"));
    assert_eq!(prompt[0]["mimeType"], json!("image/jpeg"));
    assert_eq!(prompt[0]["data"], json!("Zm9v"));
}

/// Ctrl+P answers the offer, and does nothing when there is nothing to answer.
#[test]
fn ctrl_p_switches_models_only_while_an_image_needs_it() {
    let keymap = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&keymap);
    let ctrl_p = KeyEvent::new(KeyCode::Char('p'), KeyModifiers::CONTROL);
    let mut app = App::new();
    app.image_input_supported = false;
    assert_eq!(resolve_key(&app, &mut resolver, ctrl_p), Action::Ignore);
    app.composer
        .attach_image("image/png", "QUJD", 3, "shot.png");
    assert_eq!(
        resolve_key(&app, &mut resolver, ctrl_p),
        Action::SwitchToImageModel
    );
}

/// A command line sends no image, so the one attached for the next message
/// survives it. `/model` is how a person leaves a model that cannot see.
#[test]
fn a_command_leaves_the_attached_image_for_the_next_message() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.composer
        .attach_image("image/png", "QUJD", 3, "shot.png");
    app.composer.insert_str("/model");
    apply_action(&mut app, &transport, Action::Submit).expect("open the model list");
    assert_eq!(app.composer.images().len(), 1);

    app.close_overlay();
    app.composer.insert_str("/image remove");
    apply_action(&mut app, &transport, Action::Submit).expect("remove the image");
    assert!(app.composer.images().is_empty());
}

// ---- Prompt input history (#4051) ---------------------------------------

#[test]
fn input_between_escapes_breaks_the_rewind_chord() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    apply_action(&mut app, &transport, Action::EscapeIdle).expect("first escape");
    apply_action(&mut app, &transport, Action::Insert('x')).expect("type");
    apply_action(&mut app, &transport, Action::ClearComposer).expect("clear");
    apply_action(&mut app, &transport, Action::EscapeIdle).expect("second escape");
    assert_ne!(app.ui.overlay(), Overlay::RewindPicker);
}
