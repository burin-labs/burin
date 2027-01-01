use super::*;
use harn_vm::security::{EnvironmentPolicyKind, LauncherEnvironment};

struct EnvRestore {
    _guard: burin_tui_util::test_env::EnvGuard,
}

impl EnvRestore {
    fn set(key: &'static str, value: &str) -> Self {
        let guard = burin_tui_util::test_env::EnvGuard::new(&[key]);
        guard.set(key, value);
        Self { _guard: guard }
    }

    fn unset(key: &'static str) -> Self {
        Self {
            _guard: burin_tui_util::test_env::EnvGuard::new(&[key]),
        }
    }
}

fn launcher(values: &[(&str, &str)]) -> LauncherEnvironment {
    LauncherEnvironment::from_snapshot(
        values
            .iter()
            .map(|(name, value)| (name.to_string(), value.to_string()))
            .collect(),
    )
}

fn read(launcher: &LauncherEnvironment, name: &str) -> Option<String> {
    let session = launcher
        .launch(EnvironmentPolicyKind::Inherited, Vec::new())
        .unwrap();
    harn_vm::security::lookup_env(&session, name, &|_| None, &|_, _| None).unwrap()
}

fn project(values: &[(&str, &str)]) -> captured_launch::CapturedCredentialProjection {
    project_captured_credentials(
        launcher(values),
        crate::EngineInteractivity::NonInteractive,
        true,
    )
    .unwrap()
}

fn resolve_openai(projection: &captured_launch::CapturedCredentialProjection) -> Result<String> {
    Ok(with_openai_auth(projection, || {
        harn_vm::llm::resolve_api_key("openai")
    })??)
}

fn with_openai_auth<T>(
    projection: &captured_launch::CapturedCredentialProjection,
    action: impl FnOnce() -> T,
) -> Result<T> {
    let name = "OPENAI_API_KEY".to_string();
    let grant = crate::run_authority::session_grant_spec(&name, std::slice::from_ref(&name));
    let policy = projection
        .launcher
        .launch(EnvironmentPolicyKind::Granted, vec![grant])?;
    let _scope =
        harn_vm::security::session_environment::declare_session_environment_if_absent(policy);
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    Ok(
        runtime.block_on(harn_vm::secrets::with_active_secret_provider(
            projection.provider.clone(),
            async { action() },
        )),
    )
}

#[test]
fn saved_key_reaches_provider_auth_without_becoming_a_launcher_payload() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        "BURIN_CREDENTIAL_STORE_PATH",
        "BURIN_SKIP_KEYCHAIN",
        "BURIN_HARN_SECRET_STORE_PATH",
        SECRET_PROVIDER_CHAIN_ENV,
        "OPENAI_API_KEY",
    ]);
    let workspace = tempfile::tempdir().unwrap();
    let path = workspace.path().join("credentials.json");
    guard.set("BURIN_CREDENTIAL_STORE_PATH", &path);
    let store = burin_tui_host::ProviderCredentialStore::file(&path);
    store.set("openai", "synthetic-saved-openai").unwrap();
    let root = workspace.path().to_str().unwrap();
    let catalog = burin_tui_util::model_catalog::ProviderCatalog::load_for_project(root).unwrap();
    assert!(catalog
        .providers
        .iter()
        .any(|provider| provider.id == "openai"));

    let saved = project(&[("HARN_PROJECT_ROOT", root), ("HARN_LLM_PROVIDER", "openai")]);
    burin_tui_util::test_env::assert_key(
        resolve_openai(&saved).unwrap(),
        "synthetic-saved-openai",
        "the engine's environment",
    );
    burin_tui_util::test_env::assert_key(
        read(&saved.launcher, "OPENAI_API_KEY"),
        Some(reference_for("OPENAI_API_KEY")),
        "the engine's environment",
    );

    let exported = project(&[
        ("HARN_PROJECT_ROOT", root),
        ("HARN_LLM_PROVIDER", "openai"),
        ("OPENAI_API_KEY", "synthetic-captured-export"),
    ]);
    burin_tui_util::test_env::assert_key(
        resolve_openai(&exported).unwrap(),
        "synthetic-captured-export",
        "the engine's environment",
    );

    let unrelated = project(&[
        ("HARN_PROJECT_ROOT", root),
        ("HARN_LLM_PROVIDER", "anthropic"),
    ]);
    burin_tui_util::test_env::assert_key(
        resolve_openai(&unrelated).unwrap(),
        "synthetic-saved-openai",
        "the engine's environment",
    );

    store.delete("openai").unwrap();
    assert!(
        !with_openai_auth(&unrelated, || harn_vm::llm::provider_auth_status("openai")
            .available)
        .unwrap()
    );
    assert!(resolve_openai(&unrelated).is_err());
    store.set("openai", "synthetic-added-after-launch").unwrap();
    assert!(
        with_openai_auth(&unrelated, || harn_vm::llm::provider_auth_status("openai")
            .available)
        .unwrap()
    );
    burin_tui_util::test_env::assert_key(
        resolve_openai(&unrelated).unwrap(),
        "synthetic-added-after-launch",
        "the engine's environment",
    );

    // Changing the process default cannot redirect a captured session's store.
    guard.set(
        "BURIN_CREDENTIAL_STORE_PATH",
        workspace.path().join("other.json"),
    );
    burin_tui_util::test_env::assert_key(
        resolve_openai(&unrelated).unwrap(),
        "synthetic-added-after-launch",
        "the engine's environment",
    );
    guard.set("BURIN_CREDENTIAL_STORE_PATH", &path);
    let explicit_chain = project(&[
        ("HARN_PROJECT_ROOT", root),
        ("HARN_LLM_PROVIDER", "openai"),
        (SECRET_PROVIDER_CHAIN_ENV, "env"),
    ]);
    assert!(resolve_openai(&explicit_chain).is_err());
}

#[cfg(unix)]
#[test]
fn saved_key_absence_preserves_the_automatic_harn_store_fallback() {
    use harn_vm::secrets::{
        FileSecretProvider, SecretBytes, SecretDeleteRequest, SecretScope, SecretWriteRequest,
    };
    use std::os::unix::fs::PermissionsExt;
    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        "BURIN_CREDENTIAL_STORE_PATH",
        "BURIN_SKIP_KEYCHAIN",
        "BURIN_HARN_SECRET_STORE_PATH",
        SECRET_PROVIDER_CHAIN_ENV,
        "OPENAI_API_KEY",
    ]);
    let workspace = tempfile::tempdir().unwrap();
    std::fs::set_permissions(workspace.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let burin_path = workspace.path().join("credentials.json");
    let harn_path = workspace.path().join("harn-secrets.json");
    guard.set("BURIN_CREDENTIAL_STORE_PATH", &burin_path);
    guard.set("BURIN_HARN_SECRET_STORE_PATH", &harn_path);
    let store = burin_tui_host::ProviderCredentialStore::file(&burin_path);
    let file = FileSecretProvider::new(harn_path).unwrap();
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime
        .block_on(file.put(
            &secret_id_for("OPENAI_API_KEY"),
            SecretBytes::from("synthetic-harn-fallback"),
        ))
        .unwrap();
    let projection = project(&[("HARN_PROJECT_ROOT", workspace.path().to_str().unwrap())]);
    burin_tui_util::test_env::assert_key(
        resolve_openai(&projection).unwrap(),
        "synthetic-harn-fallback",
        "the engine's environment",
    );
    assert!(
        with_openai_auth(&projection, || harn_vm::llm::provider_auth_status("openai")
            .available)
        .unwrap()
    );
    store.set("openai", "synthetic-burin-preferred").unwrap();
    burin_tui_util::test_env::assert_key(
        resolve_openai(&projection).unwrap(),
        "synthetic-burin-preferred",
        "the engine's environment",
    );
    store.delete("openai").unwrap();
    burin_tui_util::test_env::assert_key(
        resolve_openai(&projection).unwrap(),
        "synthetic-harn-fallback",
        "the engine's environment",
    );
    assert!(
        with_openai_auth(&projection, || harn_vm::llm::provider_auth_status("openai")
            .available)
        .unwrap()
    );
    let provider = projection.provider.as_ref().unwrap();
    assert!(provider.allows_local_cli_reads());
    let scope = SecretScope::Workspace {
        id: "fixture".into(),
    };
    let id = SecretId::new(scope.namespace(), "connector");
    let receipt = runtime
        .block_on(provider.write_scoped(SecretWriteRequest {
            id: id.clone(),
            scope: scope.clone(),
            value: SecretBytes::from("synthetic-connector"),
            options: Default::default(),
            audit: Default::default(),
        }))
        .unwrap();
    assert_eq!(receipt.provider, "file");
    assert!(runtime
        .block_on(file.get(&id))
        .unwrap()
        .with_exposed(|value| value == b"synthetic-connector"));
    runtime
        .block_on(provider.delete_scoped(SecretDeleteRequest {
            id: id.clone(),
            scope,
            audit: Default::default(),
        }))
        .unwrap();
    assert!(runtime
        .block_on(file.get(&id))
        .err()
        .is_some_and(|error| error.is_not_found()));
}

#[test]
fn captured_runs_resolve_their_own_keys_after_later_ambient_mutation() {
    let _lock = burin_tui_util::test_env::lock();
    let _chain = EnvRestore::set(SECRET_PROVIDER_CHAIN_ENV, "env");
    let _key = EnvRestore::set("OPENAI_API_KEY", "synthetic-later-ambient");
    let a = project(&[
        (SECRET_PROVIDER_CHAIN_ENV, "env"),
        ("OPENAI_API_KEY", "synthetic-first"),
    ]);
    let b = project(&[
        (SECRET_PROVIDER_CHAIN_ENV, "env"),
        ("OPENAI_API_KEY", "synthetic-second"),
    ]);
    burin_tui_util::test_env::assert_key(
        read(&a.launcher, "OPENAI_API_KEY"),
        Some(reference_for("OPENAI_API_KEY")),
        "the engine's environment",
    );
    burin_tui_util::test_env::assert_key(
        resolve_openai(&a).unwrap(),
        "synthetic-first",
        "the engine's environment",
    );
    burin_tui_util::test_env::assert_key(
        resolve_openai(&b).unwrap(),
        "synthetic-second",
        "the engine's environment",
    );
    burin_tui_util::test_env::assert_key(
        resolve_openai(&a).unwrap(),
        "synthetic-first",
        "the engine's environment",
    );
    burin_tui_util::test_env::assert_key(
        std::env::var("OPENAI_API_KEY").unwrap(),
        "synthetic-later-ambient",
        "the engine's environment",
    );
}

#[test]
fn a_captured_host_reference_payload_moves_into_the_run_not_the_child() {
    let _lock = burin_tui_util::test_env::lock();
    let _chain = EnvRestore::set(SECRET_PROVIDER_CHAIN_ENV, "env");
    let payload =
        EnvSecretProvider::new(REFERENCE_NAMESPACE).env_var_name(&secret_id_for("OPENAI_API_KEY"));
    let reference = reference_for("OPENAI_API_KEY");
    let projection = project(&[
        (SECRET_PROVIDER_CHAIN_ENV, "env"),
        ("OPENAI_API_KEY", &reference),
        (&payload, "synthetic-host-payload"),
    ]);
    burin_tui_util::test_env::assert_key(
        resolve_openai(&projection).unwrap(),
        "synthetic-host-payload",
        "the engine's environment",
    );
    assert!(read(&projection.launcher, &payload).is_none());
    let name = "OPENAI_API_KEY".to_string();
    let session = projection
        .launcher
        .launch(
            EnvironmentPolicyKind::Granted,
            vec![
                crate::run_authority::session_grant_spec(&name, std::slice::from_ref(&name)),
                child_secret_chain_grant(),
            ],
        )
        .unwrap();
    let child = harn_vm::security::resolve_env(&session, &|_| None, &|_, _| None).unwrap();
    assert!(!child.contains_key("OPENAI_API_KEY"));
    assert!(!child.contains_key(&payload));
    assert_eq!(
        child.get(SECRET_PROVIDER_CHAIN_ENV).map(String::as_str),
        Some("env")
    );
}

#[test]
fn a_missing_captured_auth_payload_cannot_borrow_a_later_ambient_value() {
    let _lock = burin_tui_util::test_env::lock();
    let _chain = EnvRestore::set(SECRET_PROVIDER_CHAIN_ENV, "env");
    let _payload = EnvRestore::unset("HARN_SECRET_BURIN_PROVIDER_AUTH_OPENAI_API_KEY");
    let reference = reference_for("OPENAI_API_KEY");
    let projection = project(&[
        (SECRET_PROVIDER_CHAIN_ENV, "env"),
        ("OPENAI_API_KEY", &reference),
    ]);
    assert!(
        projection.provider.is_some(),
        "a zero-staged run still binds its captured references"
    );
    assert!(resolve_openai(&projection).is_err());
    let _later = EnvRestore::set(
        "HARN_SECRET_BURIN_PROVIDER_AUTH_OPENAI_API_KEY",
        "synthetic-other-run",
    );
    assert!(
        resolve_openai(&projection).is_err(),
        "a later ambient payload must not authenticate this run"
    );
    let _connector = EnvRestore::set("HARN_SECRET_CONNECTOR_PROBE", "synthetic-connector");
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    let value = runtime
        .block_on(
            projection
                .provider
                .as_ref()
                .unwrap()
                .get(&SecretId::new("connector", "probe")),
        )
        .unwrap();
    assert!(
        value.with_exposed(|bytes| bytes == b"synthetic-connector"),
        "unrelated operator connector authority stays intact"
    );
}

#[cfg(unix)]
#[test]
fn missing_snapshot_env_layer_keeps_the_ordered_durable_fallback() {
    use harn_vm::secrets::{FileSecretProvider, SecretBytes};
    use std::os::unix::fs::PermissionsExt;
    let _lock = burin_tui_util::test_env::lock();
    let _late = EnvRestore::set(
        "HARN_SECRET_BURIN_PROVIDER_AUTH_OPENAI_API_KEY",
        "synthetic-wrong-ambient",
    );
    let directory = tempfile::tempdir().unwrap();
    std::fs::set_permissions(directory.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let file = Arc::new(FileSecretProvider::new(directory.path().join("store.json")).unwrap());
    let id = secret_id_for("OPENAI_API_KEY");
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime
        .block_on(file.put(&id, SecretBytes::from("synthetic-durable")))
        .unwrap();
    let original = ChainSecretProvider::new(
        "operator",
        vec![
            Arc::new(EnvSecretProvider::new(REFERENCE_NAMESPACE)),
            Arc::clone(&file) as Arc<dyn SecretProvider>,
        ],
    )
    .with_excluded(vec![harn_vm::secrets::ExcludedSecretProvider {
        provider: "keyring".into(),
        reason: harn_vm::secrets::SecretProviderExclusion::ParentHandoff,
    }]);
    let excluded = original.excluded().to_vec();
    let bound = super::captured_env::bind_auth_references(
        original,
        BTreeSet::from([id.clone()]),
        Arc::new(MemorySecretProvider::new("captured-empty")),
    );
    assert_eq!(bound.namespace(), "operator");
    assert_eq!(bound.excluded().len(), excluded.len());
    assert_eq!(bound.excluded()[0].provider, "keyring");
    assert!(matches!(
        bound.excluded()[0].reason,
        harn_vm::secrets::SecretProviderExclusion::ParentHandoff
    ));
    assert_eq!(
        bound
            .providers()
            .iter()
            .map(|provider| provider.kind())
            .collect::<Vec<_>>(),
        vec!["env", "file"]
    );
    let value = runtime.block_on(bound.get(&id)).unwrap();
    assert!(
        value.with_exposed(|bytes| bytes == b"synthetic-durable"),
        "missing captured env must continue into the actual file backend"
    );
}

#[test]
fn disabled_credentials_are_absent_without_mutating_the_operator() {
    let _lock = burin_tui_util::test_env::lock();
    let _key = EnvRestore::set("OPENAI_API_KEY", "synthetic-operator");
    let projection = project_captured_credentials(
        launcher(&[
            ("OPENAI_API_KEY", "synthetic-captured"),
            ("HARN_SECRET_TEST_KEY", "synthetic-payload"),
        ]),
        crate::EngineInteractivity::NonInteractive,
        false,
    )
    .unwrap();
    assert!(projection.provider.is_none());
    burin_tui_util::test_env::assert_key(
        read(&projection.launcher, "OPENAI_API_KEY"),
        Some(String::new()),
        "the engine's environment",
    );
    assert!(read(&projection.launcher, "HARN_SECRET_TEST_KEY").is_none());
    burin_tui_util::test_env::assert_key(
        std::env::var("OPENAI_API_KEY").unwrap(),
        "synthetic-operator",
        "the engine's environment",
    );
}

#[test]
fn captured_payload_classification_preserves_the_platforms_name_rule() {
    let _lock = burin_tui_util::test_env::lock();
    let _chain = EnvRestore::set(SECRET_PROVIDER_CHAIN_ENV, "env");
    let projection = project(&[
        (SECRET_PROVIDER_CHAIN_ENV, "env"),
        ("HARN_SECRET_TEST", "synthetic-upper"),
        ("harn_secret_test", "synthetic-lower"),
    ]);
    assert!(read(&projection.launcher, "HARN_SECRET_TEST").is_none());
    assert_eq!(
        read(&projection.launcher, "harn_secret_test"),
        if cfg!(windows) {
            None
        } else {
            Some("synthetic-lower".into())
        }
    );
    assert_eq!(
        read(&projection.launcher, SECRET_PROVIDER_CHAIN_ENV).as_deref(),
        Some("env")
    );
}

#[cfg(unix)]
#[test]
fn both_launch_modes_resolve_and_revoke_only_the_permitted_file() {
    use harn_vm::secrets::{
        FileSecretProvider, SecretAuditContext, SecretBytes, SecretDeleteRequest, SecretScope,
    };
    use std::os::unix::fs::PermissionsExt;
    let _lock = burin_tui_util::test_env::lock();
    let _skip = EnvRestore::unset("BURIN_SKIP_KEYCHAIN");
    let _system = EnvRestore::unset("BURIN_TEST_KEYCHAIN");
    let _ambient = EnvRestore::set("HARN_SECRET_FILE_PATH", "/must-not-use/ambient.json");
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    for interactivity in [
        crate::EngineInteractivity::Interactive,
        crate::EngineInteractivity::NonInteractive,
    ] {
        let project = tempfile::tempdir().unwrap();
        std::fs::set_permissions(project.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let path = project.path().join("harn-secrets.json");
        let _store = EnvRestore::set("BURIN_HARN_SECRET_STORE_PATH", path.to_str().unwrap());
        let saved = project.path().join("credentials.json");
        let _saved = EnvRestore::set("BURIN_CREDENTIAL_STORE_PATH", saved.to_str().unwrap());
        let id = secret_id_for("OPENAI_API_KEY");
        let file = FileSecretProvider::new(&path).unwrap();
        runtime
            .block_on(file.put(&id, SecretBytes::from("synthetic-file-grant")))
            .unwrap();
        for chain in ["file", ""] {
            let reference = reference_for("OPENAI_API_KEY");
            let projection = project_captured_credentials(
                launcher(&[
                    (SECRET_PROVIDER_CHAIN_ENV, chain),
                    ("OPENAI_API_KEY", &reference),
                ]),
                interactivity,
                true,
            )
            .unwrap();
            assert_eq!(
                read(&projection.launcher, "HARN_SECRET_FILE_PATH").as_deref(),
                path.to_str()
            );
            burin_tui_util::test_env::assert_key(
                resolve_openai(&projection).unwrap(),
                "synthetic-file-grant",
                "the engine's environment",
            );
            assert_eq!(
                std::env::var("HARN_SECRET_FILE_PATH").unwrap(),
                "/must-not-use/ambient.json"
            );
        }
        let reference = reference_for("OPENAI_API_KEY");
        let projection = project_captured_credentials(
            launcher(&[
                (SECRET_PROVIDER_CHAIN_ENV, "file"),
                ("OPENAI_API_KEY", &reference),
            ]),
            interactivity,
            true,
        )
        .unwrap();
        runtime
            .block_on(file.delete_scoped(SecretDeleteRequest {
                id,
                scope: SecretScope::system(),
                audit: SecretAuditContext::default(),
            }))
            .unwrap();
        assert!(
            resolve_openai(&projection).is_err(),
            "revocation must reach the actual provider resolver"
        );
    }
}

#[test]
fn backend_selection_refuses_mixed_or_unpermitted_stores() {
    for (chain, system, path, reason) in [
        (
            "file,env",
            true,
            Some(PathBuf::from("/private/store")),
            "mixes file",
        ),
        ("file", true, None, "no permitted host"),
        ("keyring", false, None, "system secret storage is disabled"),
    ] {
        let error = select_secret_backend(
            chain,
            crate::EngineInteractivity::NonInteractive,
            0,
            burin_tui_host::HarnSecretStoreAccess {
                file_path: path,
                allows_system_store: system,
            },
        )
        .err()
        .unwrap();
        assert!(error.to_string().contains(reason), "{error}");
    }
    let selected = select_secret_backend(
        "keyring",
        crate::EngineInteractivity::Interactive,
        0,
        burin_tui_host::HarnSecretStoreAccess {
            file_path: None,
            allows_system_store: true,
        },
    )
    .unwrap();
    assert!(
        matches!(selected, SessionSecretBackend::Configured { chain, fallback: None, .. } if chain == "keyring")
    );
    let automatic = select_secret_backend(
        "",
        crate::EngineInteractivity::Interactive,
        0,
        burin_tui_host::HarnSecretStoreAccess {
            file_path: None,
            allows_system_store: true,
        },
    )
    .unwrap();
    assert!(
        matches!(automatic, SessionSecretBackend::Configured { chain, fallback: Some("keyring"), .. } if chain == "keyring")
    );
    let headless = select_secret_backend(
        "",
        crate::EngineInteractivity::NonInteractive,
        0,
        burin_tui_host::HarnSecretStoreAccess {
            file_path: None,
            allows_system_store: true,
        },
    )
    .unwrap();
    assert!(matches!(
        headless,
        SessionSecretBackend::MemoryOnly {
            ambient_chain: "env"
        }
    ));
}

#[test]
fn each_project_sdk_snapshot_keeps_export_precedence_without_global_writes() {
    let _lock = burin_tui_util::test_env::lock();
    let _chain = EnvRestore::set(SECRET_PROVIDER_CHAIN_ENV, "env");
    let _eval = EnvRestore::unset("BURIN_EVAL_ENV_FILE");
    let _dotenv = EnvRestore::unset("BURIN_EVAL_DOTENV_PATH");
    let _root = EnvRestore::unset("HARN_PROJECT_ROOT");
    let home = tempfile::tempdir().unwrap();
    let _home = EnvRestore::set("BURIN_HOME", home.path().to_str().unwrap());
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    for root in [&a, &b] {
        burin_tui_util::workspace_trust::declare_trusted_for_run(&root.path().to_string_lossy());
    }
    std::fs::write(
        a.path().join(".env"),
        "AWS_PROFILE=synthetic-a\nAWS_ACCESS_KEY_ID=project-a\n",
    )
    .unwrap();
    std::fs::write(
        b.path().join(".env"),
        "AWS_PROFILE=synthetic-b\nAWS_ACCESS_KEY_ID=project-b\n",
    )
    .unwrap();
    for interactivity in [
        crate::EngineInteractivity::Interactive,
        crate::EngineInteractivity::NonInteractive,
    ] {
        let config = crate::EngineConfig {
            interactivity,
            ..Default::default()
        };
        for exported in [None, Some("synthetic-exported"), Some(" ")] {
            let _profile = match exported {
                Some(value) => EnvRestore::set("AWS_PROFILE", value),
                None => EnvRestore::unset("AWS_PROFILE"),
            };
            let first = crate::transport::launcher_environment(&config, a.path()).unwrap();
            let second = crate::transport::launcher_environment(&config, b.path()).unwrap();
            let expected = exported.filter(|value| !value.trim().is_empty());
            assert_eq!(
                read(&first, "AWS_PROFILE").as_deref(),
                Some(expected.unwrap_or("synthetic-a"))
            );
            assert_eq!(
                read(&second, "AWS_PROFILE").as_deref(),
                Some(expected.unwrap_or("synthetic-b"))
            );
            let _later = EnvRestore::set("AWS_PROFILE", "synthetic-later");
            assert_eq!(
                read(&first, "AWS_PROFILE").as_deref(),
                Some(expected.unwrap_or("synthetic-a"))
            );
            assert_eq!(
                read(&second, "AWS_PROFILE").as_deref(),
                Some(expected.unwrap_or("synthetic-b"))
            );
        }
    }
}
