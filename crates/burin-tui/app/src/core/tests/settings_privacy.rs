use super::*;
use crate::core::SettingsFieldId;
use burin_tui_state::Overlay;
use burin_tui_util::privacy_profile::{self, InferenceReach, PrivacyProfileEdit};

#[test]
fn settings_privacy_edit_is_explicit_and_waits_for_runtime_retirement() {
    let root = crate::core::tests::canonical_tempdir().unwrap();
    let guard = EnvGuard::new(&["BURIN_HOME"]);
    guard.set("BURIN_HOME", root.path());
    let path = root.path().join("config.json");
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.settings_config_path = Some(path.clone());
    app.session_id = Some("privacy-session".into());
    app.open_overlay(Overlay::SetupGuide);
    let keymap = burin_tui_input::KeyMap::defaults();
    let mut resolver = burin_tui_input::ChordResolver::new(&keymap);
    let action = resolve_key(&app, &mut resolver, press(KeyCode::Char('p')));
    assert_eq!(action, Action::OpenPrivacySettings);
    apply_action(&mut app, &transport, action).unwrap();
    assert_eq!(
        app.overlay_data.settings.focused_id(),
        Some(SettingsFieldId::InferenceDestination)
    );
    assert_eq!(
        privacy_profile::load_from_path(&path).unwrap(),
        None,
        "opening settings grants nothing"
    );
    assert!(
        !app.overlay_data
            .settings
            .sections()
            .iter()
            .flat_map(|section| &section.rows)
            .any(|row| row.id == SettingsFieldId::TrainingDiscounts),
        "training consent requires an explicit saved destination first"
    );

    let action = resolve_key(&app, &mut resolver, press(KeyCode::Right));
    apply_action(&mut app, &transport, action).unwrap();
    assert_eq!(
        app.pending_privacy_edit,
        Some(PrivacyProfileEdit::Destination(InferenceReach::AnyHosted))
    );
    assert!(app.restart_harn_requested);
    assert_eq!(
        privacy_profile::load_from_path(&path).unwrap(),
        None,
        "no save before positive retirement"
    );
    assert!(
        app.overlay_data.settings.privacy.is_none(),
        "pending choice is not presented as active"
    );
    app.composer.set_text("send this code");
    apply_action(&mut app, &transport, Action::Submit).unwrap();
    assert_eq!(app.composer.text(), "send this code");
    assert!(
        requests.try_recv().is_err(),
        "no model request while changing authority"
    );
    app.composer.set_text("/restart-harn");
    app.restart_harn_requested = false;
    apply_action(&mut app, &transport, Action::Submit).unwrap();
    assert!(
        app.restart_harn_requested,
        "retry control remains usable while prompts are blocked"
    );
    app.composer.set_text("/exit");
    apply_action(&mut app, &transport, Action::Submit).unwrap();
    assert!(app.should_quit, "the canonical quit alias remains usable");
    let cancel = requests.try_recv().expect("quit stops background commands");
    assert_eq!(cancel["method"], json!("session/cancel"));
    assert_eq!(cancel["params"]["sessionId"], json!("privacy-session"));
    assert!(
        requests.try_recv().is_err(),
        "recovery submits no model work"
    );
}

#[test]
fn enter_during_a_privacy_edit_sends_once_the_new_runtime_is_ready() {
    let root = crate::core::tests::canonical_tempdir().unwrap();
    let guard = EnvGuard::new(&["BURIN_HOME"]);
    guard.set("BURIN_HOME", root.path());
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.settings_config_path = Some(root.path().join("config.json"));
    app.session_id = Some("privacy-session".into());
    app.open_overlay(Overlay::Settings);
    apply_action(&mut app, &transport, Action::SettingsAdjust(1)).unwrap();
    app.close_overlay();

    app.composer.set_text("send this after");
    apply_action(&mut app, &transport, Action::Submit).unwrap();
    assert_eq!(app.composer.text(), "send this after");
    let held = super::super::actions::submit_held_prompt(&mut app, &transport).unwrap();
    assert!(
        !held && requests.try_recv().is_err(),
        "nothing leaves during the edit"
    );

    app.pending_privacy_edit = None;
    app.restart_harn_requested = false;
    assert!(super::super::actions::submit_held_prompt(&mut app, &transport).unwrap());
    super::super::actions::settle_pending_checkpoint_submission(&mut app, &transport)
        .expect("checkpoint settles");
    let saved = requests.try_recv().expect("the held message is stored");
    assert_eq!(saved["method"], json!("session/save_prompt"));
    let prompt = requests.try_recv().expect("the held message is sent");
    assert_eq!(prompt["method"], json!("session/prompt"));
    assert!(app.composer.text().is_empty());
    assert!(!super::super::actions::submit_held_prompt(&mut app, &transport).unwrap());
    assert!(requests.try_recv().is_err(), "sent exactly once");
}

#[test]
fn changing_the_text_after_enter_cancels_the_held_send() {
    let root = crate::core::tests::canonical_tempdir().unwrap();
    let guard = EnvGuard::new(&["BURIN_HOME"]);
    guard.set("BURIN_HOME", root.path());
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.settings_config_path = Some(root.path().join("config.json"));
    app.session_id = Some("privacy-session".into());
    app.prompt_held_until_ready = Some("first draft".into());
    app.composer.set_text("second thoughts");
    assert!(!super::super::actions::submit_held_prompt(&mut app, &transport).unwrap());
    assert_eq!(app.composer.text(), "second thoughts");
    assert!(requests.try_recv().is_err());
}

#[test]
fn keeping_the_current_model_leaves_the_draft_in_the_box_unheld() {
    let root = crate::core::tests::canonical_tempdir().unwrap();
    let guard = EnvGuard::new(&["BURIN_HOME"]);
    guard.set("BURIN_HOME", root.path());
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.settings_config_path = Some(root.path().join("config.json"));
    app.model_suggestion = Some(burin_host_core::ModelRoute {
        provider: "openai".into(),
        model_id: "catalog-default".into(),
        alias: None,
        tool_format: None,
        context_window: None,
        runtime_context_window: None,
        logical_model: None,
        route_substituted_from: None,
    });
    app.offer_model_suggestion_to("OpenAI", true);
    app.composer.set_text("my draft");
    super::super::actions::confirm_modal(&mut app, &transport).unwrap();
    assert_eq!(app.prompt_held_until_ready, None);
    assert_eq!(app.composer.text(), "my draft");
    assert!(requests.try_recv().is_err());
}

#[test]
fn malformed_privacy_settings_cannot_be_cycled_into_consent() {
    let root = crate::core::tests::canonical_tempdir().unwrap();
    let guard = EnvGuard::new(&["BURIN_HOME"]);
    guard.set("BURIN_HOME", root.path());
    let path = root.path().join("config.json");
    let bytes = br#"{"privacy":{"inferenceReach":"secret-canary"}}"#;
    std::fs::write(&path, bytes).unwrap();
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.settings_config_path = Some(path.clone());
    app.session_id = Some("privacy-session".into());
    app.open_overlay(Overlay::Settings);
    apply_action(&mut app, &transport, Action::SettingsAdjust(1)).unwrap();
    assert!(app.pending_privacy_edit.is_none());
    assert!(app.overlay_data.settings.privacy_invalid);
    assert_eq!(std::fs::read(&path).unwrap(), bytes);
    assert!(requests.try_recv().is_err());
    assert!(!format!("{:?}", app.overlay_data.settings.sections()).contains("secret-canary"));
}

#[test]
fn privacy_edit_hands_back_queued_and_parked_work_before_late_checkpoint_result() {
    let root = crate::core::tests::canonical_tempdir().unwrap();
    let guard = EnvGuard::new(&["BURIN_HOME"]);
    guard.set("BURIN_HOME", root.path());
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.settings_config_path = Some(root.path().join("config.json"));
    app.session_id = Some("privacy-session".into());
    app.queued_prompts.push(crate::core::app::QueuedPrompt {
        text: "queued before consent changed".into(),
        blocks: vec![json!({"type":"text", "text":"queued before consent changed"})],
        target_session_id: Some("privacy-session".into()),
        echoed_message_id: "queued-before-consent".into(),
        mode: Default::default(),
    });
    app.pending_checkpoint_submission = Some(crate::core::PendingCheckpointSubmission {
        text: "parked before consent changed".into(),
        blocks: vec![json!({"type":"text", "text":"parked before consent changed"})].into(),
        echoed_message_id: "parked-message".into(),
        mode: Default::default(),
        ticket: 41,
        save: crate::core::PromptSave::No,
        checkpoint_started: false,
        session_id: Some("privacy-session".into()),
        retry_of: None,
    });
    app.open_overlay(Overlay::Settings);
    apply_action(&mut app, &transport, Action::SettingsAdjust(1)).unwrap();
    assert!(app.queued_prompts.is_empty());
    assert!(app.pending_checkpoint_submission.is_none());
    for text in [
        "queued before consent changed",
        "parked before consent changed",
    ] {
        assert!(app.composer.text().contains(text), "{text} is not lost");
    }
    super::super::actions::deliver_pending_checkpoint_submission(
        &mut app,
        &transport,
        41,
        crate::core::PromptCheckpointOutcome::Created("late-checkpoint".into()),
    )
    .unwrap();
    assert!(!app.request_queued_prompt_delivery(&transport).unwrap());
    assert!(
        requests.try_recv().is_err(),
        "old work never reaches the newly configured runtime"
    );
    assert!(
        app.pending_privacy_edit.is_some(),
        "late completion does not clear transition custody"
    );
}

#[test]
fn settings_data_posture_reports_a_damaged_profile_instead_of_provider_defaults() {
    let root = crate::core::tests::canonical_tempdir().unwrap();
    let guard = EnvGuard::new(&["BURIN_HOME"]);
    guard.set("BURIN_HOME", root.path());
    let path = root.path().join("config.json");
    let mut app = App::new();
    app.settings_config_path = Some(path.clone());
    let posture = |app: &App| app.overlay_data.settings.data_controls_lines()[0].clone();

    std::fs::write(
        &path,
        r#"{"privacy":{"inferenceReach":"everywhere","allowTrainingDiscounts":false}}"#,
    )
    .unwrap();
    app.open_overlay(Overlay::Settings);
    assert!(
        posture(&app).starts_with("Data posture: unreadable."),
        "{}",
        posture(&app)
    );

    // Control: the same owner reads a repaired profile as a resolved posture.
    std::fs::write(
        &path,
        r#"{"privacy":{"inferenceReach":"anyHosted","allowTrainingDiscounts":false}}"#,
    )
    .unwrap();
    app.open_overlay(Overlay::Settings);
    let repaired = posture(&app);
    assert!(
        repaired.starts_with("Data posture: strictest")
            || repaired.starts_with("Data posture: provider"),
        "{repaired}"
    );
}
