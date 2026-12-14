use super::*;

#[test]
fn slash_show_paste_previews_coalesced_composer_paste() {
    let _guard = EnvGuard::new(&["BURIN_TUI_LARGE_PASTE_THRESHOLD_LINES"]);
    std::env::set_var("BURIN_TUI_LARGE_PASTE_THRESHOLD_LINES", "2");
    let (transport, _) = ChannelTransport::for_test();
    let mut app = App::new();
    apply_action(
        &mut app,
        &transport,
        Action::Paste("alpha\nbeta\ngamma".to_string()),
    )
    .expect("paste");

    let latest = run_command(&mut app, &transport, "/show-paste preview")
        .expect("show latest")
        .expect("notice");
    assert_eq!(
        latest,
        "Composer paste pb-1: line count 3, size 16 B.\nalpha\nbeta\ngamma"
    );

    let by_id = run_command(&mut app, &transport, "/show-paste preview #pb-1")
        .expect("show by id")
        .expect("notice");
    assert_eq!(by_id, latest);

    let by_index = run_command(&mut app, &transport, "/show-paste preview 1")
        .expect("show by index")
        .expect("notice");
    assert_eq!(by_index, latest);

    let err = run_command(&mut app, &transport, "/show-paste pb-99").expect_err("missing paste");
    assert_eq!(err, "No coalesced composer paste found for pb-99.");
}
#[cfg(unix)]
#[test]
fn slash_show_paste_opens_paste_in_pager_by_default() {
    let _guard = EnvGuard::new(&[
        "BURIN_TUI_OPEN_COMMAND",
        "BURIN_TUI_LARGE_PASTE_THRESHOLD_LINES",
    ]);
    std::env::set_var("BURIN_TUI_LARGE_PASTE_THRESHOLD_LINES", "2");
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let opened_path = root.path().join("opened-path.txt");
    let fake_open = root.path().join("fake-open.sh");
    burin_tui_util::test_exec::publish_shell_stub(
        &fake_open,
        &format!("printf '%s\\n' \"$1\" > '{}'\n", opened_path.display()),
    );
    std::env::set_var("BURIN_TUI_OPEN_COMMAND", &fake_open);

    let (transport, _) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(root.path().to_string_lossy().to_string());
    apply_action(
        &mut app,
        &transport,
        Action::Paste("alpha\nbeta\ngamma".to_string()),
    )
    .expect("paste");

    let notice = run_command(&mut app, &transport, "/show-paste")
        .expect("open")
        .expect("notice");
    assert_eq!(
        notice,
        "opened composer paste pb-1 (16 B) in your pager: .burin/composer-pastes/paste-pb-1.txt"
    );

    // The fake opener recorded the absolute path it was handed.
    let opened = std::fs::read_to_string(&opened_path).expect("opened path");
    assert_eq!(
        opened.trim(),
        root.path()
            .join(".burin/composer-pastes/paste-pb-1.txt")
            .to_string_lossy()
    );
    // The spool holds the full paste payload.
    let spooled =
        std::fs::read_to_string(root.path().join(".burin/composer-pastes/paste-pb-1.txt"))
            .expect("spooled paste");
    assert_eq!(spooled, "alpha\nbeta\ngamma");
}

#[test]
fn slash_show_paste_reports_empty_state() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    let err = run_command(&mut app, &transport, "/show-paste").expect_err("no paste");
    assert_eq!(
        err,
        "No coalesced composer paste is available. Paste a large payload first."
    );
}

#[test]
fn slash_menu_accepts_incomplete_query_and_exact_enter_submits() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".to_string());
    for ch in "/he".chars() {
        apply_action(&mut app, &transport, Action::Insert(ch)).expect("type");
    }

    let menu = app.composer_menu.as_ref().expect("slash menu");
    assert_eq!(menu.kind, ComposerMenuKind::SlashCommand);
    assert_eq!(menu.picker.selected().expect("selected").id, "/help");

    apply_action(&mut app, &transport, Action::ComposerMenuConfirm).expect("accept");
    assert_eq!(app.composer.text(), "/help");

    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Enter)),
        Action::Submit
    );
    app.scroll = 0;
    apply_action(&mut app, &transport, Action::Submit).expect("dispatch");
    assert!(
        req_rx.try_recv().is_err(),
        "/help is dispatched locally, not sent as a prompt"
    );
    assert!(app.notice_text().is_none());
    assert_eq!(app.scroll, burin_tui_render::FOLLOW_TRANSCRIPT_TAIL);
    let burin_tui_state::TimelineKind::Notice(help) =
        &app.timeline.items().last().expect("local help").kind
    else {
        panic!("help must appear in the transcript");
    };
    assert_eq!(
        help.code.as_deref(),
        Some(burin_tui_state::BURIN_REFERENCE_CODE)
    );
    assert!(help.text.contains("/help"));
}

#[test]
fn slash_menu_shows_category_and_scope_without_status_suffixes() {
    let (transport, _) = ChannelTransport::for_test();
    let mut app = App::new();
    for ch in "/workflow".chars() {
        apply_action(&mut app, &transport, Action::Insert(ch)).expect("type");
    }
    let menu = app.composer_menu.as_ref().expect("slash menu");
    let selected = menu.picker.selected().expect("selected command");
    assert_eq!(selected.id, "/workflow");
    assert_eq!(selected.label, "/workflow");
    assert_eq!(selected.badge.as_deref(), Some("Runtime"));
    assert_eq!(
        selected.detail.as_deref(),
        Some(concat!(
            "Inspect, run, or patch a workflow., ",
            "usage: /workflow supervisor <status|start|stop|...>, ",
            "scope: Supervisor status, start, stop, and patch flows are available in the TUI., ",
            "timing: runs after this turn"
        ))
    );
}

#[test]
fn slash_help_can_focus_on_a_command() {
    let (transport, _) = ChannelTransport::for_test();
    let mut app = App::new();

    assert!(run_command(&mut app, &transport, "/help /workflow")
        .expect("command help")
        .is_none());
    let burin_tui_state::TimelineKind::Notice(command_help) =
        &app.timeline.items().last().expect("help text").kind
    else {
        panic!("help must appear in the transcript");
    };
    let command = burin_tui_commands::lookup("/workflow").expect("workflow command");
    assert_eq!(command_help.text.lines().next(), Some(command.name));
    assert!(command_help.text.contains(command.summary));
    assert!(command_help.text.contains(&command.usage()));
    assert!(command_help
        .text
        .contains(command.status_note().expect("workflow scope")));
}

#[test]
fn slash_mode_sets_runtime_mode() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    let result = run_command(&mut app, &transport, "/mode plan").expect("ok");
    assert_eq!(app.runtime.mode(), AgentMode::Plan);
    assert_eq!(result.as_deref(), Some("Mode set to plan."));
    run_command(&mut app, &transport, "/architect").expect("ok");
    assert_eq!(app.runtime.mode(), AgentMode::Architect);
}

#[test]
fn slash_plan_requests_canonical_harn_document_in_plan_mode() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-plan".to_string());

    let notice = run_command(&mut app, &transport, "/plan --broad Add auth flow")
        .expect("plan command")
        .expect("notice");

    assert_eq!(
        notice,
        "Creating a canonical collaborative plan; the workspace will open when Harn emits it."
    );
    let mode = req_rx.try_recv().expect("mode request");
    assert_eq!(mode["method"], json!("session/set_mode"));
    assert_eq!(mode["params"]["modeId"], json!("plan"));
    let prompt = req_rx.try_recv().expect("prompt request");
    assert_eq!(prompt["method"], json!("session/prompt"));
    assert_eq!(
        prompt["params"]["prompt"][0]["text"],
        json!(
            "Create a collaborative implementation plan for: Add auth flow. Use emit_plan/update_plan so Harn emits the canonical revisioned plan document. Include concrete verification commands and end after the plan is ready for review; do not execute it."
        )
    );
}

#[test]
fn slash_plan_review_flag_uses_the_same_canonical_document_path() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-plan-review".to_string());

    let notice = run_command(&mut app, &transport, "/plan --review Add auth flow")
        .expect("plan command")
        .expect("notice");
    assert_eq!(
        notice,
        "Creating a canonical collaborative plan; the workspace will open when Harn emits it."
    );
    let mode = req_rx.try_recv().expect("mode request");
    assert_eq!(mode["method"], json!("session/set_mode"));
    let prompt = req_rx.try_recv().expect("prompt request");
    assert_eq!(
        prompt["params"]["prompt"][0]["text"],
        json!(
            "Create a collaborative implementation plan for: Add auth flow. Use emit_plan/update_plan so Harn emits the canonical revisioned plan document. Include concrete verification commands and end after the plan is ready for review; do not execute it."
        )
    );
}

#[test]
fn bare_slash_plan_reopens_the_existing_workspace_without_starting_a_turn() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-plan".to_string());
    let frames: Value = serde_json::from_str(include_str!(
        "../../../../../protocol/tests/fixtures/session_update_plan_extension.json"
    ))
    .expect("fixture");
    app.record_plan_document(
        "sess-plan",
        Some(&frames[0]["params"]["update"]["harnPlanDocument"]),
    );
    app.close_overlay();

    let notice = run_command(&mut app, &transport, "/plan")
        .expect("plan command")
        .expect("notice");
    assert_eq!(
        notice,
        "Opened the current canonical collaborative plan workspace."
    );
    assert_eq!(app.ui.overlay(), Overlay::PlanWorkspace);
    assert!(req_rx.try_recv().is_err());
}

#[test]
fn slash_theme_sets_theme_and_rejects_unknown() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    run_command(&mut app, &transport, "/theme dark").expect("ok");
    assert_eq!(app.theme, "dark");
    let err = run_command(&mut app, &transport, "/theme neon").expect_err("unknown theme");
    assert_eq!(err, "Unknown theme 'neon'. Use auto | dark | light.");
}

#[test]
fn slash_language_persists_shared_runtime_setting() {
    let _guard = EnvGuard::new(&["BURIN_HOME"]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    std::env::set_var("BURIN_HOME", dir.path());
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();

    let notice = run_command(&mut app, &transport, "/language fr")
        .expect("language")
        .expect("notice");
    assert_eq!(
        notice,
        format!(
            "Conversation language: French (fr). Saved to {}.",
            dir.path().join("config.json").display()
        )
    );
    let live = app
        .host_session_controls
        .user_language()
        .expect("the next turn carries the saved language");
    assert_eq!((live.code, live.prompt_name), ("fr", "French"));
    let saved: Value =
        serde_json::from_str(&std::fs::read_to_string(dir.path().join("config.json")).unwrap())
            .unwrap();
    assert_eq!(saved["tui"]["session"]["conversationLanguage"], json!("fr"));

    let status = run_command(&mut app, &transport, "/language")
        .expect("status")
        .expect("notice");
    assert_eq!(status, "Conversation language: French (fr).");
}

#[test]
fn slash_verbose_toggles_tool_call_render_mode() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    assert!(!app.ui.verbose_tool_calls());

    let notice = run_command(&mut app, &transport, "/verbose")
        .expect("toggle")
        .expect("notice");
    assert_eq!(notice, "Verbose tool-call rendering enabled.");
    assert!(app.ui.verbose_tool_calls());

    let notice = run_command(&mut app, &transport, "/v off")
        .expect("alias")
        .expect("notice");
    assert_eq!(notice, "Verbose tool-call rendering disabled.");
    assert!(!app.ui.verbose_tool_calls());

    let notice = run_command(&mut app, &transport, "/verbose on")
        .expect("explicit")
        .expect("notice");
    assert_eq!(notice, "Verbose tool-call rendering enabled.");
    assert!(app.ui.verbose_tool_calls());
}

#[test]
fn slash_debug_toggles_and_reports_debug_flag() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    assert!(!app.ui.debug_enabled());

    let notice = run_command(&mut app, &transport, "/debug")
        .expect("toggle")
        .expect("notice");
    assert_eq!(notice, "Debug surface enabled.");
    assert!(app.ui.debug_enabled());
    assert_eq!(app.ui.overlay(), Overlay::Debug);
    assert!(app.picker.is_none());

    let notice = run_command(&mut app, &transport, "/debug status")
        .expect("status")
        .expect("notice");
    assert_eq!(notice, "Debug surface enabled.");
    assert!(app.ui.debug_enabled());
    assert_eq!(app.ui.overlay(), Overlay::Debug);

    let notice = run_command(&mut app, &transport, "/debug off")
        .expect("disable")
        .expect("notice");
    assert_eq!(notice, "Debug surface disabled.");
    assert!(!app.ui.debug_enabled());
    assert_eq!(app.ui.overlay(), Overlay::Debug);

    run_command(&mut app, &transport, "/debug wat").expect_err("invalid");
}

#[test]
fn slash_doctor_reports_startup_diagnostics_on_demand() {
    let projects = [
        crate::core::tests::canonical_tempdir().expect("first project"),
        crate::core::tests::canonical_tempdir().expect("second project"),
    ];
    for project in &projects {
        let (transport, _) = ChannelTransport::for_test();
        let expected_root = std::fs::canonicalize(project.path()).expect("canonical project");
        let mut app = App::new_with_project_root(project.path().to_string_lossy().into_owned());
        app.record_startup_diagnostics(vec![
            "Workspace check: dirty checkout".to_string(),
            "Custom command /help is shadowed".to_string(),
        ]);

        let notice = run_command(&mut app, &transport, "/doctor")
            .expect("doctor")
            .expect("doctor text");
        assert_eq!(
            notice,
            format!(
                concat!(
                    "Burin doctor\n",
                    "Project: {}\n",
                    "Session: not started\n",
                    "Custom commands: 0 loaded\n",
                    "Startup diagnostics: 2\n",
                    "- Workspace check: dirty checkout\n",
                    "- Custom command /help is shadowed\n",
                    "{}\n\n",
                    "Related commands: /settings, /debug, /stats, /env profile doctor, ",
                    "/env sync doctor, /worktree-prune"
                ),
                expected_root.display(),
                burin_tui_engine::loopback_status_line()
            )
        );
    }
}

#[test]
fn slash_settings_opens_the_settings_overlay() {
    use burin_tui_state::Overlay;

    let (transport, _) = ChannelTransport::for_test();
    let mut app = App::new();
    app.theme = "dark".to_string();
    app.notification_config.enabled = true;
    app.notification_config.channels.desktop = true;
    app.notification_config.channels.sound = true;
    app.notification_config.channels.bell = true;
    app.notification_config.only_when_unfocused = true;
    app.notification_config.min_turn_seconds = 0;

    // `/settings` opens the modal overlay (no status-bar text) and seeds the
    // runtime mirror from live app state.
    let notice = run_command(&mut app, &transport, "/settings").expect("settings");
    assert!(
        notice.is_none(),
        "settings opens an overlay, not a text report"
    );
    assert_eq!(app.ui.overlay(), Overlay::Settings);
    assert_eq!(app.overlay_data.settings.runtime.theme, "dark");
    // The overlay mirrors live app state, so this is the interactive default
    // rather than a literal: it reads from the one owner so a future change to
    // the default cannot leave the settings overlay showing a stale tier.
    assert_eq!(
        app.overlay_data.settings.runtime.approval,
        burin_tui_permissions::permission_policy::default_interactive_rung().name
    );

    // A bare `/notify` deep-links to the Notifications section of the same
    // overlay.
    app.close_overlay();
    let bare = run_command(&mut app, &transport, "/notify").expect("notify");
    assert!(bare.is_none(), "bare /notify opens the overlay");
    assert_eq!(app.ui.overlay(), Overlay::Settings);
    assert_eq!(
        app.overlay_data.settings.focused_id(),
        Some(crate::core::SettingsFieldId::NotifEnabled)
    );

    // `/notify` sub-args keep their text-report behavior.
    app.close_overlay();
    let status = run_command(&mut app, &transport, "/notify status")
        .expect("notify status")
        .expect("notify status text");
    assert_eq!(app.ui.overlay(), Overlay::None);
    assert_eq!(
        status,
        "Notifications: enabled. Channels: desktop, sound, bell. Events: turn-complete, needs-input, failed. Fires only when unfocused."
    );
}

#[test]
fn settings_space_toggles_focused_bool_row() {
    use crate::core::SettingsFieldId;
    use burin_tui_input::{ChordResolver, KeyMap};
    use burin_tui_state::Overlay;

    let home = crate::core::tests::canonical_tempdir().expect("settings home");
    let (transport, _) = ChannelTransport::for_test();
    let mut app = App::new();
    app.settings_config_path = Some(home.path().join("config.json"));
    run_command(&mut app, &transport, "/settings").expect("settings");
    assert_eq!(app.ui.overlay(), Overlay::Settings);
    app.overlay_data
        .settings
        .focus_field(SettingsFieldId::NotifEnabled);
    assert_eq!(
        app.overlay_data.settings.focused_id(),
        Some(SettingsFieldId::NotifEnabled)
    );
    let before = app.overlay_data.settings.notifications.enabled;

    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    let action = resolve_key(&app, &mut resolver, press(KeyCode::Char(' ')));
    assert_eq!(action, Action::SettingsToggle);
    apply_action(&mut app, &transport, action).expect("toggle");
    assert_eq!(app.overlay_data.settings.notifications.enabled, !before);
}

#[test]
fn settings_enter_toggles_focused_bool_row() {
    use crate::core::SettingsFieldId;
    use burin_tui_input::{ChordResolver, KeyMap};

    let home = crate::core::tests::canonical_tempdir().expect("settings home");
    let (transport, _) = ChannelTransport::for_test();
    let mut app = App::new();
    app.settings_config_path = Some(home.path().join("config.json"));
    run_command(&mut app, &transport, "/settings").expect("settings");
    app.overlay_data
        .settings
        .focus_field(SettingsFieldId::NotifEnabled);
    assert_eq!(
        app.overlay_data.settings.focused_id(),
        Some(SettingsFieldId::NotifEnabled)
    );
    let before = app.overlay_data.settings.notifications.enabled;

    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    let action = resolve_key(&app, &mut resolver, press(KeyCode::Enter));
    assert_eq!(action, Action::SettingsToggle);
    apply_action(&mut app, &transport, action).expect("toggle");
    assert_eq!(app.overlay_data.settings.notifications.enabled, !before);
}

#[test]
fn settings_enter_on_model_row_opens_sub_picker_and_confirm_returns_to_settings() {
    use crate::core::SettingsFieldId;
    use burin_tui_state::Overlay;

    // This case is only about where the overlay returns to, but confirming
    // the picker with no session pins the model for real, and pinning writes
    // the ambient provider and model pair into the process environment.
    // Unguarded, that write is unsynchronized and outlives this case: it is
    // what broke a sibling that asserts the pair is still unset at its own
    // midpoint, and only on a runner with few enough test threads to let the
    // two overlap. The guard clears the keys, holds the shared environment
    // lock across the pin, and puts them back.
    let _guard = EnvGuard::new(&["HARN_LLM_PROVIDER", "HARN_LLM_MODEL"]);
    let (transport, _) = ChannelTransport::for_test();
    let mut app = App::new();
    run_command(&mut app, &transport, "/settings").expect("settings");

    // Walk to the Model row (a non-boolean "action" row that opens a picker).
    let mut guard = 0;
    while app.overlay_data.settings.focused_id() != Some(SettingsFieldId::Model) {
        apply_action(&mut app, &transport, Action::SettingsMove(1)).expect("move");
        guard += 1;
        assert!(guard < 64, "never reached the Model row");
    }

    apply_action(&mut app, &transport, Action::SettingsActivate).expect("activate");
    assert_eq!(app.ui.overlay(), Overlay::ModelPicker);
    assert_eq!(
        app.overlay_return,
        Some(Overlay::Settings),
        "the picker remembers Settings as its parent"
    );

    // Confirming the picker returns to Settings (not the transcript).
    apply_action(&mut app, &transport, Action::ModalConfirm).expect("confirm");
    assert_eq!(app.ui.overlay(), Overlay::Settings);
    assert!(
        app.overlay_return.is_none(),
        "parent hint cleared on return"
    );
}

#[test]
fn settings_sub_picker_esc_returns_to_settings_then_esc_closes() {
    use crate::core::SettingsFieldId;
    use burin_tui_state::Overlay;

    let (transport, _) = ChannelTransport::for_test();
    let mut app = App::new();
    run_command(&mut app, &transport, "/settings").expect("settings");
    let mut guard = 0;
    while app.overlay_data.settings.focused_id() != Some(SettingsFieldId::Model) {
        apply_action(&mut app, &transport, Action::SettingsMove(1)).expect("move");
        guard += 1;
        assert!(guard < 64, "never reached the Model row");
    }
    apply_action(&mut app, &transport, Action::SettingsActivate).expect("activate");
    assert_eq!(app.ui.overlay(), Overlay::ModelPicker);

    // Esc in the sub-picker steps back one level to Settings without closing.
    apply_action(&mut app, &transport, Action::ModalDismiss).expect("esc back");
    assert_eq!(app.ui.overlay(), Overlay::Settings);
    assert!(app.overlay_return.is_none());

    // Esc from the top-level Settings overlay closes to the transcript.
    apply_action(&mut app, &transport, Action::ModalDismiss).expect("esc close");
    assert_eq!(app.ui.overlay(), Overlay::None);
}

#[test]
fn slash_expand_and_peek_read_tool_call_timeline_data() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.tool_result_spool_threshold_bytes = usize::MAX;
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "edit-1".into(),
            tool_name: Some("edit".into()),
            status: "completed".into(),
            raw_input: Some(json!({
                "path": "a.rs",
                "old_string": "fn a() { 1 }\n",
                "new_string": "fn a() { 2 }\n"
            })),
            raw_output: Some(json!({ "summary": "Edited a.rs" })),
            error_category: None,
            mutation_status: None,
        },
    );

    // A bare `/peek` pins a persistent inline diff peek.
    let peek = run_command(&mut app, &transport, "/peek latest")
        .expect("peek")
        .expect("notice");
    assert_eq!(
        peek,
        concat!(
            "Peeking diff preview for edit a.rs:\n",
            "--- a/a.rs\n+++ b/a.rs\n@@ -1 +1 @@\n-fn a() { 1 }\n+fn a() { 2 }\n\n\n",
            "Diff peek pinned in the transcript. Use /peek none to collapse, or ",
            "/peek open to read a very large diff in your pager."
        )
    );
    assert!(app.timeline.tool_call("edit-1").unwrap().peeked);

    // `/peek compact` keeps the one-shot notice (no pin state change).
    let edit1_key = app.timeline.tool_call("edit-1").unwrap().row_key;
    app.timeline.set_tool_peeked(edit1_key, false);
    let compact_peek = run_command(&mut app, &transport, "/peek compact edit-1")
        .expect("compact peek")
        .expect("notice");
    assert_eq!(
        compact_peek,
        concat!(
            "Peeking diff preview for edit a.rs:\n",
            "--- a/a.rs\n+++ b/a.rs\n@@ -1 +1 @@\n-fn a() { 1 }\n+fn a() { 2 }\n"
        )
    );
    assert!(!app.timeline.tool_call("edit-1").unwrap().peeked);

    let expanded = run_command(&mut app, &transport, "/expand edit-1")
        .expect("expand")
        .expect("notice");
    assert_eq!(
        expanded,
        concat!(
            "Tool call edit a.rs (edit-1)\n\n",
            "input:\na.rs\n\n",
            "diff:\n--- a/a.rs\n+++ b/a.rs\n@@ -1 +1 @@\n-fn a() { 1 }\n+fn a() { 2 }\n\n\n",
            "output preview:\nEdited a.rs\n\n",
            "Expanded row pinned in the transcript. Use /expand none to collapse pinned rows."
        )
    );

    let list = run_command(&mut app, &transport, "/expand all")
        .expect("list")
        .expect("notice");
    assert_eq!(
        list,
        "Tool calls with stored output: edit a.rs (edit-1). Use /expand latest or /expand <id|index|name>."
    );
}

#[test]
fn slash_expand_reads_bounded_spooled_tool_output() {
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(root.path().to_string_lossy().to_string());
    app.tool_result_spool_threshold_bytes = 16;
    let output = "first line\nsecond line\nthird line";

    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "run-1".into(),
            tool_name: Some("run".into()),
            status: "completed".into(),
            raw_input: Some(json!({ "command": "cargo test" })),
            raw_output: Some(json!(output)),
            error_category: None,
            mutation_status: None,
        },
    );

    let expanded = run_command(&mut app, &transport, "/expand latest")
        .expect("expand")
        .expect("notice");
    assert_eq!(
        expanded,
        concat!(
            "Tool call run cargo test (run-1)\n\n",
            "input:\ncargo test\n\n",
            "output preview:\nfirst line\nsecond line\nthird line\n\n",
            "full output saved to .burin/tool-results/run-1.txt (3 lines, 33 B)\n",
            "first line\nsecond line\nthird line\n\n",
            "Expanded row pinned in the transcript. Use /expand none to collapse pinned rows."
        )
    );
}

#[test]
fn slash_expand_pins_and_collapses_tool_call_rows() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.timeline.begin_tool_call("run-1", "run");
    app.timeline.set_tool_input_preview("run-1", "cargo test");
    app.timeline
        .finish_tool_call("run-1", ToolStatus::Ok, Some("exit 0".into()));
    assert!(!app.timeline.tool_call("run-1").unwrap().expanded);

    let expanded = run_command(&mut app, &transport, "/expand latest")
        .expect("expand")
        .expect("notice");
    assert_eq!(
        expanded,
        concat!(
            "Tool call run cargo test (run-1)\n\n",
            "input:\ncargo test\n\n",
            "output preview:\nexit 0\n\n",
            "Expanded row pinned in the transcript. Use /expand none to collapse pinned rows."
        )
    );
    assert!(app.timeline.tool_call("run-1").unwrap().expanded);

    let collapsed = run_command(&mut app, &transport, "/expand none")
        .expect("collapse")
        .expect("notice");
    assert_eq!(collapsed, "Collapsed expanded tool-call rows: 1.");
    assert!(!app.timeline.tool_call("run-1").unwrap().expanded);
}

#[test]
fn slash_peek_pins_and_collapses_inline_diffs() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.tool_result_spool_threshold_bytes = usize::MAX;
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "edit-1".into(),
            tool_name: Some("edit".into()),
            status: "completed".into(),
            raw_input: Some(json!({
                "path": "a.rs",
                "old_string": "fn a() { 1 }\n",
                "new_string": "fn a() { 2 }\n"
            })),
            raw_output: Some(json!({ "summary": "Edited a.rs" })),
            error_category: None,
            mutation_status: None,
        },
    );
    assert!(!app.timeline.tool_call("edit-1").unwrap().peeked);

    let pinned = run_command(&mut app, &transport, "/peek latest")
        .expect("peek")
        .expect("notice");
    assert_eq!(
        pinned,
        concat!(
            "Peeking diff preview for edit a.rs:\n",
            "--- a/a.rs\n+++ b/a.rs\n@@ -1 +1 @@\n-fn a() { 1 }\n+fn a() { 2 }\n\n\n",
            "Diff peek pinned in the transcript. Use /peek none to collapse, or ",
            "/peek open to read a very large diff in your pager."
        )
    );
    assert!(app.timeline.tool_call("edit-1").unwrap().peeked);

    // Collapsing with no pins reports the no-op path before pinning again.
    let collapsed = run_command(&mut app, &transport, "/peek none")
        .expect("collapse")
        .expect("notice");
    assert_eq!(collapsed, "Collapsed pinned inline diff peeks: 1.");
    assert!(!app.timeline.tool_call("edit-1").unwrap().peeked);

    let empty = run_command(&mut app, &transport, "/peek none")
        .expect("collapse")
        .expect("notice");
    assert_eq!(empty, "No inline diff peeks are pinned.");
}

#[cfg(unix)]
#[test]
fn slash_peek_open_hands_diff_to_pager_with_override() {
    let _guard = EnvGuard::new(&["BURIN_TUI_OPEN_COMMAND"]);
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let opened_path = root.path().join("opened-diff.txt");
    let fake_open = root.path().join("fake-open.sh");
    burin_tui_util::test_exec::publish_shell_stub(
        &fake_open,
        &format!("printf '%s\\n' \"$1\" > '{}'\n", opened_path.display()),
    );
    std::env::set_var("BURIN_TUI_OPEN_COMMAND", &fake_open);

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(root.path().to_string_lossy().to_string());
    app.tool_result_spool_threshold_bytes = usize::MAX;
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "edit-1".into(),
            tool_name: Some("edit".into()),
            status: "completed".into(),
            raw_input: Some(json!({
                "path": "a.rs",
                "old_string": "fn a() { 1 }\n",
                "new_string": "fn a() { 2 }\n"
            })),
            raw_output: Some(json!({ "summary": "Edited a.rs" })),
            error_category: None,
            mutation_status: None,
        },
    );

    let notice = run_command(&mut app, &transport, "/peek open latest")
        .expect("open")
        .expect("notice");
    assert_eq!(
        notice,
        "opened the edit a.rs diff (62 B) in your pager: .burin/tool-diffs/diff-edit-1.diff"
    );
    let opened = std::fs::read_to_string(opened_path).expect("opened path");
    assert_eq!(
        opened.trim(),
        root.path()
            .join(".burin/tool-diffs/diff-edit-1.diff")
            .to_string_lossy()
    );
    let spooled = std::fs::read_to_string(root.path().join(".burin/tool-diffs/diff-edit-1.diff"))
        .expect("spooled diff");
    assert_eq!(
        spooled,
        "--- a/a.rs\n+++ b/a.rs\n@@ -1 +1 @@\n-fn a() { 1 }\n+fn a() { 2 }\n"
    );
}

#[cfg(unix)]
#[test]
fn slash_expand_open_launches_spooled_tool_output_with_override() {
    let _guard = EnvGuard::new(&["BURIN_TUI_OPEN_COMMAND"]);
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let opened_path = root.path().join("opened-path.txt");
    let fake_open = root.path().join("fake-open.sh");
    burin_tui_util::test_exec::publish_shell_stub(
        &fake_open,
        &format!("printf '%s\\n' \"$1\" > '{}'\n", opened_path.display()),
    );
    std::env::set_var("BURIN_TUI_OPEN_COMMAND", &fake_open);

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(root.path().to_string_lossy().to_string());
    app.tool_result_spool_threshold_bytes = 16;
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "run-1".into(),
            tool_name: Some("run".into()),
            status: "completed".into(),
            raw_input: Some(json!({ "command": "cargo test" })),
            raw_output: Some(json!("first line\nsecond line\nthird line")),
            error_category: None,
            mutation_status: None,
        },
    );

    let notice = run_command(&mut app, &transport, "/expand open latest")
        .expect("open")
        .expect("notice");
    assert_eq!(
        notice,
        "opened saved output .burin/tool-results/run-1.txt (33 B)"
    );
    let opened = std::fs::read_to_string(opened_path).expect("opened path");
    assert_eq!(
        opened.trim(),
        root.path()
            .join(".burin/tool-results/run-1.txt")
            .to_string_lossy()
    );
}

#[test]
fn slash_expand_open_rejects_resident_output_without_spool() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.timeline.begin_tool_call("run-1", "run");
    app.timeline
        .finish_tool_call("run-1", ToolStatus::Ok, Some("exit 0".into()));

    let err = run_command(&mut app, &transport, "/expand open latest").expect_err("no spool");
    assert_eq!(err, "No saved tool output to open yet.");
}

#[test]
fn slash_expand_open_missing_spooled_output_fails_loudly() {
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(root.path().to_string_lossy().to_string());
    app.timeline.begin_tool_call("run-missing", "run");
    app.timeline.set_tool_output_spool(
        "run-missing",
        ToolResultSpool {
            path: ".burin/tool-results/missing.txt".into(),
            byte_len: 42,
            line_count: 2,
        },
    );

    let err = run_command(&mut app, &transport, "/expand open latest").expect_err("missing spool");
    assert_eq!(
        err,
        format!(
            "Could not read saved output {}: No such file or directory (os error 2)",
            root.path()
                .join(".burin/tool-results/missing.txt")
                .display()
        )
    );
}

#[test]
fn slash_copy_writes_tool_output_through_clipboard_override() {
    let _guard = EnvGuard::new(&["BURIN_TEST_CLIPBOARD_OUTPUT"]);
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let copied_path = install_fake_clipboard(root.path());

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.timeline
        .append_message(MessageRole::Assistant, "assistant text");
    app.timeline.begin_tool_call("run-ansi", "run");
    app.timeline.finish_tool_call(
        "run-ansi",
        ToolStatus::Ok,
        Some("ok\n\u{1b}[31mred\u{1b}[0m".into()),
    );

    let notice = run_command(&mut app, &transport, "/copy latest")
        .expect("copy")
        .expect("notice");
    assert_eq!(notice, "copied 6 B");
    let copied = std::fs::read_to_string(copied_path).expect("copied output");
    assert_eq!(copied, "ok\nred");

    let notice = run_command(&mut app, &transport, "/copy tool latest")
        .expect("copy explicit tool")
        .expect("notice");
    assert_eq!(notice, "copied 6 B");
    let copied = std::fs::read_to_string(install_fake_clipboard(root.path()))
        .expect("copied explicit tool output");
    assert_eq!(copied, "ok\nred");
}

#[test]
fn slash_copy_assistant_message_through_clipboard_override() {
    let _guard = EnvGuard::new(&["BURIN_TEST_CLIPBOARD_OUTPUT"]);
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let copied_path = install_fake_clipboard(root.path());

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    let message_id = app
        .timeline
        .append_message(MessageRole::Assistant, "ok\n\u{1b}[31mred\u{1b}[0m");

    let notice = run_command(&mut app, &transport, "/copy assistant")
        .expect("copy")
        .expect("notice");
    assert_eq!(
        notice,
        format!("copied 6 B from assistant message {message_id}")
    );
    let copied = std::fs::read_to_string(copied_path).expect("copied message");
    assert_eq!(copied, "ok\nred");
}

#[test]
fn slash_copy_assistant_message_resolves_id_and_recent_index() {
    let _guard = EnvGuard::new(&["BURIN_TEST_CLIPBOARD_OUTPUT"]);
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let copied_path = install_fake_clipboard(root.path());

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    let first_id = app
        .timeline
        .append_message(MessageRole::Assistant, "first answer");
    let second_id = app
        .timeline
        .append_message(MessageRole::Assistant, "second answer");

    let by_id = run_command(&mut app, &transport, &format!("/copy message {first_id}"))
        .expect("copy by id")
        .expect("notice");
    assert_eq!(
        by_id,
        format!("copied 12 B from assistant message {first_id}")
    );
    let copied = std::fs::read_to_string(&copied_path).expect("copied by id");
    assert_eq!(copied, "first answer");

    let by_index = run_command(&mut app, &transport, "/copy response 1")
        .expect("copy by index")
        .expect("notice");
    assert_eq!(
        by_index,
        format!("copied 13 B from assistant message {second_id}")
    );
    let copied = std::fs::read_to_string(&copied_path).expect("copied by index");
    assert_eq!(copied, "second answer");

    let by_previous = run_command(&mut app, &transport, "/copy assistant 2")
        .expect("copy previous by index")
        .expect("notice");
    assert_eq!(
        by_previous,
        format!("copied 12 B from assistant message {first_id}")
    );
    let copied = std::fs::read_to_string(copied_path).expect("copied previous by index");
    assert_eq!(copied, "first answer");
}

#[test]
fn slash_copy_assistant_message_missing_target_fails_loudly() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.timeline
        .append_message(MessageRole::Assistant, "available answer");

    let err =
        run_command(&mut app, &transport, "/copy assistant msg-404").expect_err("missing message");
    assert_eq!(err, "No assistant message found for msg-404.");
}

#[test]
fn slash_copy_all_writes_role_labeled_transcript_through_clipboard_override() {
    let _guard = EnvGuard::new(&["BURIN_TEST_CLIPBOARD_OUTPUT"]);
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let copied_path = install_fake_clipboard(root.path());

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.timeline
        .append_message(MessageRole::User, "what is 2+2?");
    app.timeline
        .append_message(MessageRole::Assistant, "4\n\u{1b}[31mred\u{1b}[0m");

    let notice = run_command(&mut app, &transport, "/copy all")
        .expect("copy all")
        .expect("notice");
    // The export runs through the shared transcript projection now, so a
    // heading is separated from its body by a blank line like every other
    // markdown section. It also carries tool calls and notices, which this
    // two-message fixture happens not to have. ANSI is still stripped on the
    // way to the clipboard.
    assert_eq!(notice, "Copied 42 B from transcript messages: 2.");
    let copied = std::fs::read_to_string(copied_path).expect("copied transcript");
    assert_eq!(copied, "## User\n\nwhat is 2+2?\n\n## Assistant\n\n4\nred");
}

#[test]
fn slash_copy_transcript_reports_empty_state() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    let err = run_command(&mut app, &transport, "/copy transcript").expect_err("empty transcript");
    assert_eq!(err, "No conversation to copy yet.");
}

#[test]
fn slash_copy_code_extracts_fenced_blocks_from_latest_assistant() {
    let _guard = EnvGuard::new(&["BURIN_TEST_CLIPBOARD_OUTPUT"]);
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let copied_path = install_fake_clipboard(root.path());

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.timeline.append_message(
        MessageRole::Assistant,
        "Try:\n```rust\nfn main() {}\n```\nor in shell:\n```sh\nls -a\n```\n",
    );

    let all = run_command(&mut app, &transport, "/copy code")
        .expect("copy code")
        .expect("notice");
    assert_eq!(
        all,
        "Copied code blocks from assistant message msg-1: 2 (19 B)."
    );
    let copied = std::fs::read_to_string(&copied_path).expect("copied code");
    assert_eq!(copied, "fn main() {}\n\nls -a");

    let second = run_command(&mut app, &transport, "/copy code 2")
        .expect("copy code 2")
        .expect("notice");
    assert_eq!(
        second,
        "Copied code block 2 of 2 from assistant message msg-1 (5 B)."
    );
    let copied = std::fs::read_to_string(&copied_path).expect("copied second block");
    assert_eq!(copied, "ls -a");

    let oob = run_command(&mut app, &transport, "/copy code 9").expect_err("out of range");
    assert_eq!(
        oob,
        "Assistant message msg-1 contains 2 code blocks; block 9 is out of range."
    );

    let bad = run_command(&mut app, &transport, "/copy code nope").expect_err("bad selector");
    assert_eq!(
        bad,
        "Invalid code-block number \"nope\"; use /copy code or /copy code <n>."
    );
}

#[test]
fn slash_copy_code_without_blocks_fails_loudly() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    let id = app
        .timeline
        .append_message(MessageRole::Assistant, "no code here");
    let err = run_command(&mut app, &transport, "/copy code").expect_err("no code");
    assert_eq!(
        err,
        format!("No fenced code block in assistant message {id}.")
    );
}

#[test]
fn slash_copy_user_message_through_clipboard_override() {
    let _guard = EnvGuard::new(&["BURIN_TEST_CLIPBOARD_OUTPUT"]);
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let copied_path = install_fake_clipboard(root.path());

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.timeline
        .append_message(MessageRole::Assistant, "an answer");
    let user_id = app
        .timeline
        .append_message(MessageRole::User, "my question");

    let notice = run_command(&mut app, &transport, "/copy user")
        .expect("copy user")
        .expect("notice");
    assert_eq!(notice, format!("copied 11 B from user message {user_id}"));
    let copied = std::fs::read_to_string(copied_path).expect("copied user message");
    assert_eq!(copied, "my question");
}

#[test]
fn slash_copy_streams_spooled_tool_output_through_clipboard_override() {
    let _guard = EnvGuard::new(&["BURIN_TEST_CLIPBOARD_OUTPUT"]);
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let copied_path = install_fake_clipboard(root.path());

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(root.path().to_string_lossy().to_string());
    app.tool_result_spool_threshold_bytes = 16;
    let output = "first line\nsecond line\nthird line";
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "run-1".into(),
            tool_name: Some("run".into()),
            status: "completed".into(),
            raw_input: Some(json!({ "command": "cargo test" })),
            raw_output: Some(json!(output)),
            error_category: None,
            mutation_status: None,
        },
    );

    let notice = run_command(&mut app, &transport, "/copy latest")
        .expect("copy")
        .expect("notice");
    assert_eq!(notice, "copied 33 B from .burin/tool-results/run-1.txt");
    let copied = std::fs::read_to_string(copied_path).expect("copied output");
    assert_eq!(copied, output);
}

#[test]
fn slash_copy_missing_spooled_output_fails_loudly() {
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(root.path().to_string_lossy().to_string());
    app.timeline.begin_tool_call("run-missing", "run");
    app.timeline.set_tool_output_spool(
        "run-missing",
        ToolResultSpool {
            path: ".burin/tool-results/missing.txt".into(),
            byte_len: 42,
            line_count: 2,
        },
    );

    let err = run_command(&mut app, &transport, "/copy latest").expect_err("missing spool");
    assert_eq!(
        err,
        format!(
            "Could not read saved output {}: No such file or directory (os error 2)",
            root.path()
                .join(".burin/tool-results/missing.txt")
                .display()
        )
    );
}
