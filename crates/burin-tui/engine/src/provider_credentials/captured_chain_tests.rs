use super::*;
use harn_vm::security::LauncherEnvironment;

fn project(values: &[(&str, &str)]) -> Result<captured_launch::CapturedCredentialProjection> {
    project_captured_credentials(
        LauncherEnvironment::from_snapshot(
            values
                .iter()
                .map(|(name, value)| (name.to_string(), value.to_string()))
                .collect(),
        ),
        crate::EngineInteractivity::NonInteractive,
        true,
    )
}

#[test]
fn captured_chain_does_not_select_a_later_ambient_backend() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        SECRET_PROVIDER_CHAIN_ENV,
        SECRET_NAMESPACE_ENV,
        "BURIN_SKIP_KEYCHAIN",
    ]);
    guard.set(SECRET_PROVIDER_CHAIN_ENV, "unsupported-later-backend");
    guard.set(SECRET_NAMESPACE_ENV, "later-namespace");
    guard.set("BURIN_SKIP_KEYCHAIN", "1");
    let projection = project(&[
        (SECRET_PROVIDER_CHAIN_ENV, "env"),
        (SECRET_NAMESPACE_ENV, "captured-namespace"),
        ("OPENAI_API_KEY", "synthetic-captured-key"),
    ])
    .expect("the captured env-only chain must not read a later backend");
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    let value = runtime
        .block_on(
            projection
                .provider
                .unwrap()
                .get(&secret_id_for("OPENAI_API_KEY")),
        )
        .expect("the captured credential must remain resolvable");
    assert!(value.with_exposed(|bytes| bytes == b"synthetic-captured-key"));
}

#[test]
fn captured_chain_keeps_its_namespace_without_staging_a_raw_key() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        SECRET_PROVIDER_CHAIN_ENV,
        SECRET_NAMESPACE_ENV,
        "BURIN_SKIP_KEYCHAIN",
    ]);
    guard.set(SECRET_PROVIDER_CHAIN_ENV, "env");
    guard.set(SECRET_NAMESPACE_ENV, "later-namespace");
    guard.set("BURIN_SKIP_KEYCHAIN", "1");
    let reference = reference_for("OPENAI_API_KEY");
    let projection = project(&[
        (SECRET_PROVIDER_CHAIN_ENV, "env"),
        (SECRET_NAMESPACE_ENV, "captured-namespace"),
        ("OPENAI_API_KEY", &reference),
    ])
    .unwrap();
    assert_eq!(
        projection.provider.unwrap().namespace(),
        "captured-namespace"
    );
}

#[test]
fn captured_chain_keeps_harns_order_and_exclusions() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&[SECRET_PROVIDER_CHAIN_ENV]);
    guard.set(SECRET_PROVIDER_CHAIN_ENV, "unsupported-later-backend");
    let chain = captured_launch::captured_secret_chain("keyring,env", "captured").unwrap();
    assert_eq!(chain.namespace(), "captured");
    assert_eq!(
        chain
            .providers()
            .iter()
            .map(|provider| provider.kind())
            .collect::<Vec<_>>(),
        vec!["keyring", "env"]
    );
    let env_only = captured_launch::captured_secret_chain("env", "captured").unwrap();
    assert_eq!(env_only.excluded().len(), 1);
    assert_eq!(env_only.excluded()[0].provider, "keyring");
    assert!(matches!(&env_only.excluded()[0].reason,
        harn_vm::secrets::SecretProviderExclusion::ChainOverride { variable, value }
            if variable == SECRET_PROVIDER_CHAIN_ENV && value == "env"));
    assert!(
        captured_launch::captured_secret_chain("unsupported-captured-backend", "captured").is_err()
    );
}

#[test]
fn captured_chain_keeps_a_received_parent_store_closed() {
    use harn_vm::secrets::{
        with_parent_secret_handoff, ParentSecretHandoff, SecretBytes, SecretProviderExclusion,
    };
    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        SECRET_PROVIDER_CHAIN_ENV,
        SECRET_NAMESPACE_ENV,
        "BURIN_SKIP_KEYCHAIN",
        "HARN_SECRET_UNRECEIVED_VALUE",
    ]);
    guard.set(SECRET_PROVIDER_CHAIN_ENV, "unsupported-later-backend");
    guard.set("BURIN_SKIP_KEYCHAIN", "1");
    guard.set(
        "HARN_SECRET_UNRECEIVED_VALUE",
        "synthetic-ambient-must-not-fallback",
    );
    let id = secret_id_for("OPENAI_API_KEY");
    let mut source = MemorySecretProvider::new("parent");
    source.insert(id.clone(), "synthetic-parent-value");
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let handoff = ParentSecretHandoff::capture(&source, [id.clone()])
            .await
            .unwrap();
        with_parent_secret_handoff(Some(handoff), async {
            let reference = reference_for("OPENAI_API_KEY");
            let projection = project(&[
                (SECRET_PROVIDER_CHAIN_ENV, "env"),
                (SECRET_NAMESPACE_ENV, "captured"),
                ("OPENAI_API_KEY", &reference),
            ])
            .unwrap();
            let provider = projection.provider.unwrap();
            let value = provider.get(&id).await.unwrap();
            assert!(value.with_exposed(|bytes| bytes == b"synthetic-parent-value"));
            assert!(provider
                .put(&id, SecretBytes::from("synthetic-replacement"))
                .await
                .is_err());
            assert!(provider
                .get(&SecretId::new("unreceived", "value"))
                .await
                .is_err());
            let chain = captured_launch::captured_secret_chain("env", "captured").unwrap();
            assert_eq!(chain.namespace(), "captured");
            assert!(chain
                .excluded()
                .iter()
                .all(|excluded| matches!(excluded.reason, SecretProviderExclusion::ParentHandoff)));
            assert!(!chain.excluded().is_empty());
        })
        .await;
    });
}

#[cfg(unix)]
#[test]
fn received_parent_store_dominates_permitted_file_and_raw_capture() {
    use harn_vm::secrets::{
        with_parent_secret_handoff, FileSecretProvider, ParentSecretHandoff, SecretBytes,
    };
    use std::os::unix::fs::PermissionsExt;
    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        "BURIN_SKIP_KEYCHAIN",
        "BURIN_TEST_KEYCHAIN",
        "BURIN_HARN_SECRET_STORE_PATH",
        "BURIN_CREDENTIAL_STORE_PATH",
    ]);
    let directory = tempfile::tempdir().unwrap();
    std::fs::set_permissions(directory.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = directory.path().join("harn-secrets.json");
    guard.set("BURIN_HARN_SECRET_STORE_PATH", path.to_str().unwrap());
    guard.set(
        "BURIN_CREDENTIAL_STORE_PATH",
        directory.path().join("credentials.json"),
    );
    let id = secret_id_for("OPENAI_API_KEY");
    let file = FileSecretProvider::new(&path).unwrap();
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        file.put(&id, SecretBytes::from("synthetic-unreceived-file")).await.unwrap();
        let source = MemorySecretProvider::new("parent");
        let handoff = ParentSecretHandoff::capture(&source, []).await.unwrap();
        with_parent_secret_handoff(Some(handoff), async {
            let reference = reference_for("OPENAI_API_KEY");
            for chain in ["file", ""] {
                for value in [reference.as_str(), "synthetic-unreceived-raw"] {
                    let projection = project(&[(SECRET_PROVIDER_CHAIN_ENV, chain), ("OPENAI_API_KEY", value)]).unwrap();
                    assert!(projection.provider.unwrap().get(&id).await.is_err(),
                        "closed received authority must not borrow permitted-file or raw captured credentials");
                }
            }
        }).await;
    });
}
