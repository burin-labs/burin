use super::*;
use burin_tui_protocol::HostResponder;
use burin_tui_util::test_env::EnvGuard;

fn spec(name: &str, retention: InputRetention) -> InputSpec {
    SessionInputManager::spec(name.into(), InputKind::Secret, retention, Vec::new(), 0).unwrap()
}

#[test]
fn missing_input_requests_offer_the_entry_path_for_the_actual_surface() {
    let directory = tempfile::tempdir().unwrap();
    for interactive in [false, true] {
        let responder = crate::BurinHostResponder::with_config(
            directory.path(),
            crate::HostConfig {
                interactive_user_present: interactive,
                ..Default::default()
            },
        );
        let response = responder.respond(
            "host/call",
            &serde_json::json!({"name":"session_inputs.request", "args":{"name":"SERVICE_KEY"}}),
        );
        let burin_tui_protocol::HostResponse::Ok(result) = response else {
            panic!("the declared request capability must be reached")
        };
        assert_eq!(result["status"], "needs_input");
        assert_eq!(result["name"], "SERVICE_KEY");
        let message = result["message"].as_str().unwrap();
        if interactive {
            assert!(message.contains("/secrets add SERVICE_KEY"));
        } else {
            assert!(message.contains("--session-inputs"));
            assert!(message.contains("relaunch"));
            assert!(!message.contains("/secrets"));
        }
        assert!(message.contains("must not be pasted into the conversation"));
    }
}

#[test]
fn preferences_share_settings_without_replacing_other_surfaces_or_future_fields() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("config.json");
    burin_tui_durable_file::replace_json(
        &path,
        &serde_json::json!({
            "editor": {"fontSize": 14},
            "sessionInputs": {"futurePreference": true}
        }),
    )
    .unwrap();
    let manager = SessionInputManager::new(Some(path.clone()), None);
    let preferences = InputPreferences {
        default_retention: InputRetention::Duration { minutes: 30 },
        erase_clipboard_after_adding: false,
    };
    manager.save_preferences(preferences.clone()).unwrap();
    assert_eq!(manager.preferences().unwrap(), preferences);
    let root: serde_json::Value =
        serde_json::from_slice(&burin_tui_durable_file::read(&path).unwrap()).unwrap();
    assert_eq!(root["editor"]["fontSize"], 14);
    assert_eq!(root["sessionInputs"]["futurePreference"], true);
    burin_tui_durable_file::replace(&path, b"malformed settings").unwrap();
    assert_eq!(
        manager.save_preferences(preferences),
        Err(InputManagerError::StorageFailed)
    );
    assert_eq!(
        burin_tui_durable_file::read(&path).unwrap(),
        b"malformed settings"
    );
}

#[test]
fn private_transfer_uses_the_shared_contract_and_descriptions_omit_values() {
    let manager = SessionInputManager::new(None, None);
    manager
        .put(
            spec("SERVICE_KEY", InputRetention::Session),
            "opaque-transfer-canary".into(),
            false,
            0,
        )
        .unwrap();
    let description = serde_json::to_string(&manager.list(0)).unwrap();
    assert!(description.contains("SERVICE_KEY"));
    assert!(!description.contains("opaque-transfer-canary"));
    let frames = manager.private_control_frames("execution", 0).unwrap();
    let mut frame: serde_json::Value = serde_json::from_str(&frames[0]).unwrap();
    assert_eq!(frame["sessionId"], "execution");
    let snapshot = serde_json::from_value(frame["command"]["snapshot"].take()).unwrap();
    let mut runtime = SessionInputs::default();
    runtime.apply_private_snapshot(snapshot, 0).unwrap();
    assert_eq!(
        runtime
            .with_value(
                "SERVICE_KEY",
                harn_execution_policy::session_inputs::InputUse::Command,
                0,
                str::to_owned
            )
            .unwrap(),
        "opaque-transfer-canary"
    );
    manager.reset();
    assert!(manager.list(0).is_empty());
}

#[test]
fn a_save_started_before_clear_cannot_grant_into_the_new_conversation() {
    let manager = SessionInputManager::new(None, None);
    let revision = manager.revision(0);
    manager.reset();
    assert_eq!(
        manager.commit(
            revision,
            spec("KEY", InputRetention::Session),
            "stale-save-canary".into(),
            false,
            0
        ),
        Err(InputManagerError::SessionChanged)
    );
    assert!(manager.list(0).is_empty());
    manager
        .put(
            spec("KEY", InputRetention::Session),
            "current-canary".into(),
            false,
            0,
        )
        .unwrap();
    let revision = manager.revision(0);
    manager.remove("KEY");
    assert_eq!(
        manager.commit(
            revision,
            spec("KEY", InputRetention::Session),
            "stale-save-canary".into(),
            true,
            0
        ),
        Err(InputManagerError::SessionChanged)
    );
    assert!(manager.list(0).is_empty());
}

#[test]
fn saved_inputs_require_encryption_and_are_not_automatically_regranted() {
    let environment = EnvGuard::new(&[
        "BURIN_SKIP_KEYCHAIN",
        "BURIN_TEST_KEYCHAIN_OPT_IN",
        "BURIN_CREDENTIAL_FILE_KEY",
        "BURIN_CREDENTIAL_FILE_KEY_FILE",
    ]);
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("credentials.json");
    let manager = SessionInputManager::new(None, Some(path.clone()));
    assert_eq!(
        manager.put(
            spec("KEY", InputRetention::Saved),
            "saved-input-canary".into(),
            false,
            0
        ),
        Err(InputManagerError::SecureStorageUnavailable)
    );
    assert!(manager.list(0).is_empty());
    assert!(!path.exists());
    environment.set("BURIN_CREDENTIAL_FILE_KEY", "fixture-encryption-passphrase");
    manager
        .put(
            spec("KEY", InputRetention::Saved),
            "saved-input-canary".into(),
            false,
            0,
        )
        .unwrap();
    let sealed = crate::credentials::encrypted_file::EncryptedFileStore::sibling_of(&path);
    let bytes = burin_tui_durable_file::read(&sealed).unwrap();
    assert!(!String::from_utf8_lossy(&bytes).contains("saved-input-canary"));
    manager.reset();
    assert!(manager.list(0).is_empty());
    assert_eq!(manager.saved(0).unwrap()[0].spec.name, "KEY");
    let revision = manager.revision(0);
    assert!(matches!(
        manager.use_saved("KEY", Some(InputKind::Variable), false, 0),
        Err(InputManagerError::InvalidInput { .. })
    ));
    assert!(manager.list(0).is_empty());
    assert_eq!(manager.revision(0), revision);
    manager
        .use_saved("KEY", Some(InputKind::Secret), false, 0)
        .unwrap();
    assert_eq!(manager.list(0)[0].spec.name, "KEY");
    manager.delete_saved("KEY").unwrap();
    assert!(manager.saved(0).unwrap().is_empty());
    assert_eq!(
        manager.list(0)[0].spec.name,
        "KEY",
        "deleting a saved copy does not silently revoke a live grant"
    );
    let variable = SessionInputManager::spec(
        "REGION".into(),
        InputKind::Variable,
        InputRetention::Saved,
        Vec::new(),
        0,
    )
    .unwrap();
    manager.put(variable, "north".into(), false, 0).unwrap();
    manager.reset();
    assert!(matches!(
        manager.use_saved("REGION", Some(InputKind::Secret), false, 0),
        Err(InputManagerError::InvalidInput { .. })
    ));
    assert!(manager.list(0).is_empty());
    let restored = manager
        .use_saved("REGION", Some(InputKind::Variable), false, 0)
        .unwrap();
    assert_eq!(restored.spec.kind, InputKind::Variable);
    assert_eq!(restored.value.as_deref(), Some("north"));
}

#[tokio::test]
async fn configuration_resolves_only_explicit_sources_and_rejects_inline_values() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("inputs.json");
    burin_tui_durable_file::replace_json(
        &path,
        &serde_json::json!({"inputs":[{
            "input":{"name":"SERVICE_KEY"}, "source":{"kind":"environment","name":"DEPLOY_KEY"}
        }]}),
    )
    .unwrap();
    let manager = SessionInputManager::new(None, None);
    let mut requested = Vec::new();
    let sources = manager
        .configure_from_file(&path, 0, |name| {
            requested.push(name.to_owned());
            std::future::ready(Some("bootstrap-canary".into()))
        })
        .await
        .unwrap();
    assert_eq!(requested, ["DEPLOY_KEY"]);
    assert_eq!(sources, ["DEPLOY_KEY"]);
    assert_eq!(manager.list(0)[0].spec.name, "SERVICE_KEY");
    burin_tui_durable_file::replace_json(&path, &serde_json::json!({"inputs":[{
        "input":{"name":"OTHER"}, "source":{"kind":"environment","name":"OTHER_KEY","value":"inline-canary"}
    }]})).unwrap();
    assert_eq!(
        manager
            .configure_from_file(&path, 0, |name| {
                requested.push(name);
                std::future::ready(None)
            })
            .await,
        Err(InputManagerError::InvalidConfiguration)
    );
    assert_eq!(
        requested,
        ["DEPLOY_KEY"],
        "invalid configuration must not read another source"
    );
}
