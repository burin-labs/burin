use super::*;

#[test]
fn credentials_round_trip_through_file_store() {
    let _store_env = credential_store_resolution();
    let dir = TempDir::new().unwrap();
    let config = HostConfig {
        credential_store_path: Some(dir.path().join("credentials.json")),
        ..Default::default()
    };
    let responder = BurinHostResponder::with_config(dir.path().to_path_buf(), config);

    assert_eq!(
        host_call(
            &responder,
            "credentials.set",
            json!({ "account": "openai", "value": "sk-openai" }),
        ),
        json!({ "account": "openai", "stored": true })
    );
    assert_eq!(
        host_call(
            &responder,
            "credentials.set",
            json!({ "account": "anthropic", "value": "sk-anthropic" }),
        ),
        json!({ "account": "anthropic", "stored": true })
    );
    assert_eq!(
        host_call(&responder, "credentials.list", json!({})),
        json!(["anthropic", "openai"])
    );
    burin_tui_util::test_env::assert_key(
        host_call(
            &responder,
            "credentials.get",
            json!({ "account": "openai" }),
        ),
        json!({ "account": "openai", "value": "sk-openai" }),
        "credentials.get",
    );
    assert_eq!(
        host_call(
            &responder,
            "credentials.delete",
            json!({ "account": "openai" }),
        ),
        json!({ "account": "openai", "deleted": true })
    );
    burin_tui_util::test_env::assert_key(
        host_call(
            &responder,
            "credentials.get",
            json!({ "account": "openai" }),
        ),
        json!({ "account": "openai", "value": null }),
        "credentials.get",
    );
}

#[test]
fn credentials_use_process_file_override_when_host_config_is_unspecified() {
    let _store_env = credential_store_resolution();
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("credentials.json");
    let env = EnvGuard::new(&["BURIN_CREDENTIAL_STORE_PATH"]);
    env.set("BURIN_CREDENTIAL_STORE_PATH", &path);
    ProviderCredentialStore::file(&path)
        .set("duffel/test-access-token", "test-token")
        .unwrap();

    let responder =
        BurinHostResponder::with_config(dir.path().to_path_buf(), HostConfig::default());

    burin_tui_util::test_env::assert_key(
        host_call(
            &responder,
            "credentials.get",
            json!({ "account": "duffel/test-access-token" }),
        ),
        json!({ "account": "duffel/test-access-token", "value": "test-token" }),
        "credentials.get",
    );
}

#[test]
fn credentials_use_declared_process_environment_before_the_durable_store() {
    let _store_env = credential_store_resolution();
    let dir = TempDir::new().unwrap();
    let env = EnvGuard::new(&["BURIN_TEST_CONNECTED_SERVICE_TOKEN"]);
    env.set("BURIN_TEST_CONNECTED_SERVICE_TOKEN", "process-token");
    let store_path = dir.path().join("credentials.json");
    ProviderCredentialStore::file(&store_path)
        .set("example/access-token", "stored-token")
        .unwrap();
    let config = HostConfig {
        credential_store_path: Some(store_path),
        ..Default::default()
    };
    let responder = BurinHostResponder::with_config(dir.path().to_path_buf(), config);

    burin_tui_util::test_env::assert_key(
        host_call(
            &responder,
            "credentials.get",
            json!({
                "account": "example/access-token",
                "environment_names": ["BURIN_TEST_CONNECTED_SERVICE_TOKEN"],
            }),
        ),
        json!({
            "account": "example/access-token",
            "source": "environment:BURIN_TEST_CONNECTED_SERVICE_TOKEN",
            "value": "process-token",
        }),
        "credentials.get",
    );
}

#[test]
fn credentials_use_canonical_dotenv_before_the_durable_store() {
    let _store_env = credential_store_resolution();
    let dir = TempDir::new().unwrap();
    let dotenv_dir = TempDir::new().unwrap();
    let dotenv_path = dotenv_dir.path().join("connector.env");
    std::fs::write(
        &dotenv_path,
        "BURIN_TEST_CONNECTED_SERVICE_TOKEN=dotenv-token\n",
    )
    .unwrap();
    let env = EnvGuard::new(&[
        "BURIN_EVAL_ENV_FILE",
        "BURIN_EVAL_DOTENV_PATH",
        "BURIN_TEST_CONNECTED_SERVICE_TOKEN",
    ]);
    env.set("BURIN_EVAL_ENV_FILE", &dotenv_path);
    env.remove("BURIN_TEST_CONNECTED_SERVICE_TOKEN");
    let store_path = dir.path().join("credentials.json");
    ProviderCredentialStore::file(&store_path)
        .set("example/access-token", "stored-token")
        .unwrap();
    let responder = BurinHostResponder::with_config(
        dir.path().to_path_buf(),
        HostConfig {
            credential_store_path: Some(store_path),
            ..Default::default()
        },
    );

    burin_tui_util::test_env::assert_key(
        host_call(
            &responder,
            "credentials.get",
            json!({
                "account": "example/access-token",
                "environment_names": ["BURIN_TEST_CONNECTED_SERVICE_TOKEN"],
            }),
        ),
        json!({
            "account": "example/access-token",
            "source": "dotenv:BURIN_TEST_CONNECTED_SERVICE_TOKEN",
            "value": "dotenv-token",
        }),
        "credentials.get",
    );
}

#[test]
fn credentials_reject_invalid_environment_names() {
    let _store_env = credential_store_resolution();
    let dir = TempDir::new().unwrap();
    let config = HostConfig {
        credential_store_path: Some(dir.path().join("credentials.json")),
        ..Default::default()
    };
    let responder = BurinHostResponder::with_config(dir.path().to_path_buf(), config);

    let result = host_call(
        &responder,
        "credentials.get",
        json!({"account": "example/access-token", "environment_names": ["lowercase"]}),
    );
    assert!(result["error"].as_str().unwrap().contains("uppercase"));
}

#[test]
fn credentials_validate_args_like_swift_host() {
    let _store_env = credential_store_resolution();
    let dir = TempDir::new().unwrap();
    let config = HostConfig {
        credential_store_path: Some(dir.path().join("credentials.json")),
        ..Default::default()
    };
    let responder = BurinHostResponder::with_config(dir.path().to_path_buf(), config);

    burin_tui_util::test_env::assert_key(
        host_call(&responder, "credentials.get", json!({})),
        json!({ "error": "credentials.get requires { account }" }),
        "credentials.get",
    );
    assert_eq!(
        host_call(
            &responder,
            "credentials.set",
            json!({ "account": "openai" }),
        ),
        json!({ "error": "credentials.set requires a string value" })
    );
    assert_eq!(
        host_call(&responder, "credentials.delete", json!({})),
        json!({ "error": "credentials.delete requires { account }" })
    );
    match responder.respond(
        "host/call",
        &json!({ "name": "credentials.rotate", "args": {} }),
    ) {
        HostResponse::Err { code, message } => {
            assert_eq!(code, JSONRPC_METHOD_NOT_FOUND);
            assert!(message.contains("credentials.rotate"), "{message}");
        }
        other => panic!("unsupported credential op must fail loudly: {other:?}"),
    }
}

// ---- the store-path override is test-only ------------------

/// The production direction, asserted directly. A test binary is always a debug
/// build, so the ambient answer inside this process is always "allowed" — the
/// only way to state a claim about a shipped binary is to pass the input.
#[test]
fn a_release_build_ignores_the_credential_store_path_override() {
    use crate::credentials::credential_store_override_for;
    let configured = std::ffi::OsStr::new("/tmp/attacker-credentials.json");

    assert_eq!(
        credential_store_override_for(Some(configured), false),
        None,
        "a release build must not let an environment variable choose where \
         provider credentials are read from and written to"
    );
    assert_eq!(
        credential_store_override_for(Some(configured), true),
        Some(std::path::PathBuf::from("/tmp/attacker-credentials.json")),
        "hermetic runs must still get their fixture store"
    );
    assert_eq!(credential_store_override_for(None, true), None);
    assert_eq!(credential_store_override_for(None, false), None);
}

/// The decoy, on the production reader rather than the pure function: with the
/// store path set to a file that must never be opened and every ambient test
/// sentinel exported, a release build resolves no override at all.
#[test]
fn ambient_test_sentinels_cannot_unlock_the_credential_store_path() {
    use burin_tui_util::test_only_override::test_only_overrides_allowed_for;

    let env = EnvGuard::new(&[
        "BURIN_CREDENTIAL_STORE_PATH",
        "BURIN_TESTING",
        "NODE_ENV",
        "VITEST",
        "CI",
        "TEST",
    ]);
    let decoy = std::path::PathBuf::from("/tmp/burin-6476-decoy-credentials.json");
    env.set("BURIN_CREDENTIAL_STORE_PATH", &decoy);
    env.remove("BURIN_TESTING");
    env.set("NODE_ENV", "test");
    env.set("VITEST", "true");
    env.set("CI", "1");
    env.set("TEST", "1");

    let release_allows =
        test_only_overrides_allowed_for(false, std::env::var("BURIN_TESTING").ok().as_deref());
    assert!(
        !release_allows,
        "NODE_ENV/VITEST/CI/TEST must not unlock a release build"
    );
    assert_eq!(
        crate::credentials::credential_store_override_for(
            std::env::var_os("BURIN_CREDENTIAL_STORE_PATH").as_deref(),
            release_allows,
        ),
        None,
        "the decoy store path must be inert in a release build"
    );
    assert!(
        !decoy.exists(),
        "the decoy path must never be opened or created"
    );
}
