use super::super::actions::{
    apply_action, resolve_key, settle_pending_checkpoint_submission, Action,
};
use super::*;
use burin_tui_host::ProviderCredentialStore;
use burin_tui_input::{ChordResolver, KeyMap};
use burin_tui_state::Overlay;

fn first_run_catalog() -> Value {
    json!({
        "providers": [
            {
                "id": "openrouter",
                "display_name": "OpenRouter",
                "classification": "hosted",
                "auth": {"required": true, "env": ["OPENROUTER_API_KEY"]}
            },
            {
                "id": "ollama",
                "display_name": "Ollama",
                "classification": "local",
                "auth": {"required": false, "env": []}
            }
        ],
        "models": [
            {"provider": "openrouter", "id": "qwen/qwen3.6-flash"},
            {"provider": "ollama", "id": "gemma4:31b-nvfp4"}
        ],
        "variants": [
            {
                "id": "balanced",
                "label": "Balanced",
                "description": "Hosted default",
                "provider": "openrouter",
                "model_id": "qwen/qwen3.6-flash",
                "automatic_eligibility": {
                    "schema": "harn.automatic_model_eligibility.v1",
                    "decision": "eligible",
                    "receipts": [
                        {
                            "kind": "tool_call_fidelity",
                            "source": "setup-guide-test",
                            "observed_at": "2026-08-09",
                            "harn_version": "v0.10.67",
                            "passed": 3,
                            "trials": 3
                        },
                        {
                            "kind": "provider_health",
                            "source": "setup-guide-test",
                            "observed_at": "2026-08-09",
                            "harn_version": "v0.10.67",
                            "passed": 3,
                            "trials": 3
                        }
                    ]
                }
            },
            {
                "id": "local",
                "label": "Local",
                "description": "Local fallback",
                "provider": "ollama",
                "model_id": "gemma4:31b-nvfp4"
            }
        ],
        "qc_defaults": {"ollama": "gemma4:31b-nvfp4"}
    })
}

#[test]
fn first_launch_key_affordance_reaches_hidden_entry_then_first_task() {
    let root = crate::core::tests::canonical_tempdir().expect("project root");
    write_provider_catalog(root.path(), first_run_catalog());
    let catalog = burin_tui_util::paths::project_provider_catalog_path(root.path());
    let credential_store = root.path().join("credentials.json");
    // Declared and set through one guard. The three paths used to be written
    // with a raw `set_var` next to a hand-listed guard, so the list and the
    // writes could drift without anything noticing.
    let _guard = burin_tui_util::test_env::first_run(
        &catalog,
        &root.path().join("config"),
        &credential_store,
    );

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(root.path().to_string_lossy().into_owned());
    app.session_id = Some("first-session".to_string());
    app.maybe_open_startup_setup_guide();
    assert_eq!(app.ui.overlay(), Overlay::SetupGuide);

    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    let action = resolve_key(&app, &mut resolver, press(KeyCode::Char('k')));
    assert_eq!(action, Action::StartSetupKeyEntry);
    apply_action(&mut app, &transport, action).expect("open hidden key entry");
    assert_eq!(app.ui.overlay(), Overlay::None);
    assert!(matches!(
        app.pending_credential_entry.as_ref().map(|pending| &pending.target),
        Some(PendingCredentialTarget::Provider { provider }) if provider == "openrouter"
    ));
    assert!(app
        .notice_text()
        .is_some_and(|notice| notice.contains("Input is hidden")));

    let secret = "test-only-openrouter-key";
    for ch in secret.chars() {
        apply_action(&mut app, &transport, Action::Insert(ch)).expect("type hidden key");
    }
    apply_action(&mut app, &transport, Action::Submit).expect("store hidden key");
    assert!(app.pending_credential_entry.is_none());
    assert!(app.composer.is_empty());
    assert!(!app.setup_guide.missing_runtime_key());
    assert_eq!(
        app.setup_guide.active_model.as_ref().unwrap().key_status(),
        "stored in Burin"
    );
    assert_eq!(
        ProviderCredentialStore::file(&credential_store)
            .get("openrouter")
            .expect("read stored key")
            .as_deref(),
        Some(secret)
    );
    assert!(!app.notice_text().unwrap_or_default().contains(secret));

    let task = "Explain this repository";
    for ch in task.chars() {
        apply_action(&mut app, &transport, Action::Insert(ch)).expect("type first task");
    }
    apply_action(&mut app, &transport, Action::Submit).expect("submit first task");
    settle_pending_checkpoint_submission(&mut app, &transport).expect("checkpoint settles");
    let saved = req_rx.try_recv().expect("save request");
    assert_eq!(saved["method"], json!("session/save_prompt"));
    let request = req_rx.try_recv().expect("first task request");
    assert_eq!(request["method"], json!("session/prompt"));
    assert_eq!(request["params"]["sessionId"], json!("first-session"));
    assert_eq!(request["params"]["prompt"][0]["text"], json!(task));

    let mut relaunched = App::new_with_project_root(root.path().to_string_lossy().into_owned());
    relaunched.maybe_open_startup_setup_guide();
    assert_eq!(relaunched.ui.overlay(), Overlay::None);
    assert_eq!(
        relaunched
            .setup_guide
            .active_model
            .as_ref()
            .unwrap()
            .key_status(),
        "stored in Burin"
    );
}

#[test]
fn first_launch_guide_is_advisory_for_typed_and_pasted_tasks() {
    let root = crate::core::tests::canonical_tempdir().expect("project root");
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(root.path().to_string_lossy().into_owned());
    app.open_overlay(Overlay::SetupGuide);

    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    for (index, ch) in "/services".chars().enumerate() {
        let action = resolve_key(&app, &mut resolver, press(KeyCode::Char(ch)));
        assert_eq!(action, Action::Insert(ch));
        apply_action(&mut app, &transport, action).expect("type through setup guide");
        if index == 0 {
            assert_eq!(app.ui.overlay(), Overlay::None);
        }
    }
    assert_eq!(app.composer.text(), "/services");

    app.composer.clear();
    app.open_overlay(Overlay::SetupGuide);
    apply_action(
        &mut app,
        &transport,
        Action::Paste("query services".to_string()),
    )
    .expect("paste through setup guide");
    assert_eq!(app.ui.overlay(), Overlay::None);
    assert_eq!(app.composer.text(), "query services");
}
