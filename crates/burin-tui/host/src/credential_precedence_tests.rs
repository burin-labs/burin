//! The credential precedence order, proven against a real credential store.
//!
//! `burin-tui-util` owns the order but cannot open a store, so its own tests
//! drive the last hop through a stub. These tests close that gap by wiring the
//! actual [`ProviderCredentialStore`] in, which is what bc#6303 was about: a key
//! written by `burin headless keys set <provider>` read back as missing because
//! model preflight stopped after the environment step.

use burin_tui_util::model_catalog::{preflight_provider_key_with_catalog, ProviderCatalog};
use burin_tui_util::provider_env::{resolve_credential, CredentialSource, DurableCredentialSource};
use burin_tui_util::test_env::EnvGuard;
use serde_json::json;

use super::credentials::ProviderCredentialStore;

/// The catalog's declared credential variable for the fixture provider.
///
/// Deliberately unlikely to exist in an ambient environment: a real value here
/// would satisfy the environment step and make the store-only cases vacuous.
const FIXTURE_KEY_ENV: &str = "BURIN_TEST_CREDENTIAL_PRECEDENCE_API_KEY";
const FIXTURE_PROVIDER: &str = "fixture";

fn fixture_catalog() -> ProviderCatalog {
    burin_tui_util::model_catalog::model_catalog_test_fixtures::fixture_catalog(
        &json!({
            "providers": [
                {
                    "id": FIXTURE_PROVIDER,
                    "display_name": "Fixture Cloud",
                    "classification": "hosted",
                    "auth": { "required": true, "env": [FIXTURE_KEY_ENV] }
                }
            ],
            "models": [
                {
                    "id": "fixture-model",
                    "name": "Fixture Model",
                    "provider": FIXTURE_PROVIDER,
                    "context_window": 128000
                }
            ],
            "aliases": [],
        })
        .to_string(),
    )
    .expect("fixture catalog")
}

/// A store backed by a temp file, so no test touches the OS keychain.
fn file_store(dir: &tempfile::TempDir) -> ProviderCredentialStore {
    ProviderCredentialStore::file(dir.path().join("credentials.json"))
}

#[test]
fn preflight_finds_a_provider_key_held_only_in_the_credential_store() {
    let dir = tempfile::tempdir().unwrap();
    let _guard = EnvGuard::new(&[FIXTURE_KEY_ENV]);

    let store = file_store(&dir);
    // The account is the provider id, exactly what `keys set <provider>` writes.
    store.set(FIXTURE_PROVIDER, "stored-credential").unwrap();

    // The project root is an empty temp dir, so no `.env` can satisfy this and
    // the durable store is the only step left that can.
    preflight_provider_key_with_catalog(
        dir.path().to_str().unwrap(),
        &fixture_catalog(),
        FIXTURE_PROVIDER,
        Some(&store),
    )
    .expect("a key in the credential store must satisfy preflight");
}

#[test]
fn preflight_reports_missing_when_the_store_holds_no_key_either() {
    // Negative control: identical to the test above except that nothing was
    // ever stored. Without this, a preflight that simply always succeeded
    // would pass the regression test.
    let dir = tempfile::tempdir().unwrap();
    let _guard = EnvGuard::new(&[FIXTURE_KEY_ENV]);

    let store = file_store(&dir);

    let error = preflight_provider_key_with_catalog(
        dir.path().to_str().unwrap(),
        &fixture_catalog(),
        FIXTURE_PROVIDER,
        Some(&store),
    )
    .expect_err("no step supplies the credential, so preflight must fail");
    let message = error.to_string();
    // The error still names the environment variable to set. It must never
    // carry a credential value.
    assert!(message.contains(FIXTURE_KEY_ENV), "message: {message}");
}

#[test]
fn the_store_reports_a_missing_account_as_absent_not_an_error() {
    let dir = tempfile::tempdir().unwrap();
    let store = file_store(&dir);
    burin_tui_util::test_env::assert_key(
        store.credential("never-stored").expect("store is readable"),
        None,
        "resolve_credential",
    );
}

#[test]
fn credentials_get_and_preflight_agree_on_the_same_stored_key() {
    // bc#6303 was a two-owners-for-one-question defect: `credentials.get` saw
    // the stored key and preflight did not. Both now route through
    // `resolve_credential`, so this pins them to the same answer.
    let dir = tempfile::tempdir().unwrap();
    let _guard = EnvGuard::new(&[FIXTURE_KEY_ENV]);

    let store = file_store(&dir);
    store.set(FIXTURE_PROVIDER, "stored-credential").unwrap();
    let root = dir.path().to_str().unwrap();

    let resolved = resolve_credential(
        root,
        FIXTURE_PROVIDER,
        &[FIXTURE_KEY_ENV.to_string()],
        Some(&store),
    )
    .expect("resolution must not error")
    .expect("the stored credential resolves");
    assert_eq!(resolved.0, CredentialSource::DurableStore);

    preflight_provider_key_with_catalog(root, &fixture_catalog(), FIXTURE_PROVIDER, Some(&store))
        .expect("preflight must agree that the credential exists");
}

#[test]
fn the_environment_still_precedes_the_credential_store() {
    let dir = tempfile::tempdir().unwrap();
    let guard = EnvGuard::new(&[FIXTURE_KEY_ENV]);
    guard.set(FIXTURE_KEY_ENV, "from-environment");

    let store = file_store(&dir);
    store.set(FIXTURE_PROVIDER, "from-store").unwrap();

    let resolved = resolve_credential(
        dir.path().to_str().unwrap(),
        FIXTURE_PROVIDER,
        &[FIXTURE_KEY_ENV.to_string()],
        Some(&store),
    )
    .expect("resolution must not error")
    .expect("a credential is available");
    assert_eq!(
        resolved.0,
        CredentialSource::Environment(FIXTURE_KEY_ENV.to_string())
    );
    burin_tui_util::test_env::assert_key(resolved.1, "from-environment", "resolve_credential");
}
