//! Preflight's walk down the credential precedence order (bc#6303).
//!
//! The order itself is owned by `provider_env::resolve_credential`; these
//! cases pin the steps preflight reaches through it, including the durable
//! hop that the environment-only scan used to skip.

use super::model_catalog_test_fixtures::{catalog, empty_project_root};
use super::*;
use crate::test_env::EnvGuard;

/// A durable store holding exactly one account, standing in for the
/// host's credential store (which lives above this crate).
struct StubDurableStore {
    account: String,
    value: String,
}

impl StubDurableStore {
    fn holding(account: &str) -> Self {
        Self {
            account: account.to_string(),
            value: "stored-credential".to_string(),
        }
    }

    fn holding_value(account: &str, value: &str) -> Self {
        Self {
            account: account.to_string(),
            value: value.to_string(),
        }
    }
}

impl provider_env::DurableCredentialSource for StubDurableStore {
    fn credential(&self, account: &str) -> Result<Option<String>, String> {
        Ok((account == self.account).then(|| self.value.clone()))
    }
}

/// A durable store that separates the two questions and counts each, standing
/// in for a keychain where reading an item's value costs an access dialog and
/// listing account names costs nothing.
struct CountingDurableStore {
    accounts: Vec<String>,
    value_reads: std::cell::RefCell<Vec<String>>,
    presence_reads: std::cell::RefCell<usize>,
}

impl CountingDurableStore {
    fn holding(accounts: &[&str]) -> Self {
        Self {
            accounts: accounts.iter().map(|account| account.to_string()).collect(),
            value_reads: std::cell::RefCell::new(Vec::new()),
            presence_reads: std::cell::RefCell::new(0),
        }
    }
}

impl provider_env::DurableCredentialSource for CountingDurableStore {
    fn credential(&self, account: &str) -> Result<Option<String>, String> {
        self.value_reads.borrow_mut().push(account.to_string());
        Ok(self
            .accounts
            .iter()
            .any(|held| held == account)
            .then(|| "stored-credential".to_string()))
    }

    fn has_credential(&self, account: &str) -> Result<bool, String> {
        *self.presence_reads.borrow_mut() += 1;
        Ok(self.accounts.iter().any(|held| held == account))
    }
}

/// A durable store that cannot be read at all.
struct UnreadableDurableStore;

impl provider_env::DurableCredentialSource for UnreadableDurableStore {
    fn credential(&self, _account: &str) -> Result<Option<String>, String> {
        Err("store unavailable".to_string())
    }
}

#[test]
fn preflight_accepts_a_credential_held_only_in_the_durable_store() {
    // bc#6303: nothing exported, no dotenv, the key present only in the
    // durable store — preflight reported it missing because it stopped
    // after the environment step.
    let dir = empty_project_root();
    let root = dir.path().to_str().unwrap();
    let catalog = catalog();
    let _guard = EnvGuard::new(&["BURIN_TEST_FIXTURE_API_KEY"]);

    // The store is keyed by provider id — the same account
    // `burin headless keys set <provider>` writes.
    let store = StubDurableStore::holding("fixture");
    preflight_provider_key_with_catalog(root, &catalog, "fixture", Some(&store))
        .expect("a credential in the durable store must satisfy preflight");
}

#[test]
fn preflight_reports_missing_when_no_step_supplies_the_credential() {
    // Negative control for the test above. The durable hop is wired and
    // reachable, but holds a different account, so the fix cannot pass by
    // making preflight succeed unconditionally.
    let dir = empty_project_root();
    let root = dir.path().to_str().unwrap();
    let catalog = catalog();
    let _guard = EnvGuard::new(&["BURIN_TEST_FIXTURE_API_KEY"]);

    let store = StubDurableStore::holding("a-different-provider");
    let err = preflight_provider_key_with_catalog(root, &catalog, "fixture", Some(&store))
        .expect_err("no step supplies the credential, so preflight must fail");
    assert!(matches!(err, ResolveError::MissingApiKey { .. }));
}

#[test]
fn preflight_rejects_a_blank_durable_credential() {
    // A stored-but-empty value is not a credential; treating it as one
    // would trade "missing key" at config time for a provider auth
    // failure at dispatch.
    let dir = empty_project_root();
    let root = dir.path().to_str().unwrap();
    let catalog = catalog();
    let _guard = EnvGuard::new(&["BURIN_TEST_FIXTURE_API_KEY"]);

    let store = StubDurableStore::holding_value("fixture", "   ");
    let err = preflight_provider_key_with_catalog(root, &catalog, "fixture", Some(&store))
        .expect_err("a blank stored value must not satisfy preflight");
    assert!(matches!(err, ResolveError::MissingApiKey { .. }));
}

#[test]
fn preflight_treats_an_unreadable_durable_store_as_missing() {
    // Model resolution runs at startup, so a store that times out or
    // errors must degrade to "no credential" rather than failing the
    // whole resolution with a store error.
    let dir = empty_project_root();
    let root = dir.path().to_str().unwrap();
    let catalog = catalog();
    let _guard = EnvGuard::new(&["BURIN_TEST_FIXTURE_API_KEY"]);

    let err = preflight_provider_key_with_catalog(
        root,
        &catalog,
        "fixture",
        Some(&UnreadableDurableStore),
    )
    .expect_err("an unreadable store supplies nothing");
    assert!(matches!(err, ResolveError::MissingApiKey { .. }));

    // ...but the environment still wins ahead of it, so an unreadable
    // store never masks a credential an earlier step already supplied.
    std::env::set_var("BURIN_TEST_FIXTURE_API_KEY", "sk-test");
    preflight_provider_key_with_catalog(root, &catalog, "fixture", Some(&UnreadableDurableStore))
        .expect("the environment step precedes the durable store");
}

/// The popup-spam invariant: deciding which providers have a key must never
/// read a stored secret.
///
/// Every read of a `com.burin` Keychain item raises its own access dialog when
/// this binary is not on the item's ACL, and the picker asks this question once
/// per auth-required catalog provider — 38 of them in the shipped catalog —
/// every time it opens. Presence is answerable from the account listing, which
/// raises none.
///
/// Falsifier: route `credential_is_available` back through `resolve_credential`
/// and `value_reads` is non-empty.
#[test]
fn picker_readiness_decides_availability_without_reading_any_stored_secret() {
    let dir = empty_project_root();
    let root = dir.path().to_str().unwrap();
    let catalog = catalog();
    let _guard = EnvGuard::new(&["BURIN_TEST_FIXTURE_API_KEY"]);

    let store = CountingDurableStore::holding(&["fixture"]);
    let readiness = PickerHostReadiness::resolve(root, &catalog, Some(&store));

    assert!(
        store.value_reads.borrow().is_empty(),
        "readiness read stored secrets for {:?}",
        store.value_reads.borrow()
    );
    // Guard against passing vacuously: the sweep must actually have reached the
    // durable hop for the one provider that needs a credential and has none in
    // the environment.
    assert!(*store.presence_reads.borrow() > 0);
    assert!(
        readiness.configured_providers.contains("fixture"),
        "a key held only in the durable store still marks the provider configured"
    );
}

/// Negative control for the case above, so the prompt-free path cannot pass by
/// reporting every provider configured.
#[test]
fn picker_readiness_reports_a_provider_the_durable_store_does_not_hold() {
    let dir = empty_project_root();
    let root = dir.path().to_str().unwrap();
    let catalog = catalog();
    let _guard = EnvGuard::new(&["BURIN_TEST_FIXTURE_API_KEY"]);

    let store = CountingDurableStore::holding(&["a-different-provider"]);
    let readiness = PickerHostReadiness::resolve(root, &catalog, Some(&store));

    assert!(store.value_reads.borrow().is_empty());
    assert!(!readiness.configured_providers.contains("fixture"));
    // Providers that need no credential stay configured regardless.
    assert!(readiness.configured_providers.contains("ollama"));
}

#[test]
fn environment_precedes_the_durable_store() {
    // Precedence, not just presence: when both supply a credential the
    // environment value is the one that resolves.
    let dir = empty_project_root();
    let _guard = EnvGuard::new(&["BURIN_TEST_FIXTURE_API_KEY"]);
    std::env::set_var("BURIN_TEST_FIXTURE_API_KEY", "from-environment");

    let store = StubDurableStore::holding_value("fixture", "from-store");
    let resolved = provider_env::resolve_credential(
        dir.path().to_str().unwrap(),
        "fixture",
        &["BURIN_TEST_FIXTURE_API_KEY".to_string()],
        Some(&store),
    )
    .expect("resolution must not error")
    .expect("a credential is available");
    assert_eq!(
        resolved.0,
        provider_env::CredentialSource::Environment("BURIN_TEST_FIXTURE_API_KEY".to_string())
    );
    crate::test_env::assert_key(resolved.1, "from-environment", "resolve_credential");
}
