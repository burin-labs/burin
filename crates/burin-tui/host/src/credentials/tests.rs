//! Credential-store cases.
//!
//! Split out of `credentials.rs` so the module stays under the repository's
//! Rust file-length cap; it is the same `mod tests` it has always been.

use super::access_policy::{SKIP_KEYCHAIN_ENV, TEST_KEYCHAIN_OPT_IN_ENV};
use super::keyring_store::{
    durable_store_from_keyring_probe, durable_store_from_keyring_probe_with, KeyringBackend,
};
use super::*;
use crate::tests::test_env::EnvGuard;
use std::sync::Arc;
use tempfile::TempDir;

/// The product claim, on this very process: a unit-test binary resolving
/// the process default store must get an inert one.
///
/// Before the test-process term this returned `Keychain` on macOS and the
/// developer's real `~/.config/burin/credentials.json` elsewhere.
#[test]
fn this_test_process_resolves_an_inert_default_credential_store() {
    let _env = EnvGuard::new(&[
        SKIP_KEYCHAIN_ENV,
        TEST_KEYCHAIN_OPT_IN_ENV,
        CREDENTIAL_STORE_PATH_ENV,
    ]);

    // Guard against passing for the wrong reason: with all three keys
    // cleared, the only term that can deny is the test-process one.
    assert_eq!(
        system_credential_access(),
        SystemCredentialAccess::TestProcess
    );
    assert!(ProviderCredentialStore::new()
        .expect("resolve the process default credential store")
        .is_disabled());
}

/// An explicitly supplied file store is hermetic, so the test-process term
/// must not turn `BURIN_CREDENTIAL_STORE_PATH` into a silent no-op — while
/// `BURIN_SKIP_KEYCHAIN` keeps outranking it, as it always has.
#[test]
fn an_explicit_file_override_survives_the_test_process_term() {
    let env = EnvGuard::new(&[
        SKIP_KEYCHAIN_ENV,
        TEST_KEYCHAIN_OPT_IN_ENV,
        CREDENTIAL_STORE_PATH_ENV,
    ]);
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("credentials.json");

    let store = ProviderCredentialStore::resolve(Some(&path)).unwrap();
    assert!(!store.is_disabled());
    store.set("openai", "placeholder").unwrap();
    assert_eq!(
        store.get("openai").unwrap(),
        Some("placeholder".to_string())
    );

    env.set(SKIP_KEYCHAIN_ENV, "1");
    assert!(ProviderCredentialStore::resolve(Some(&path))
        .unwrap()
        .is_disabled());
}

/// bc#7611: with a key configured the file fallback is the sealed sibling, the
/// plaintext file's secrets move into it and the plaintext file goes, and the
/// backend says which store it is. Without the key, the same resolution stays
/// on plaintext and names the sealed file it cannot open.
///
/// Drives `resolve_with_key` rather than the environment: other tests in this
/// binary resolve file stores without an env guard, and a process-wide key
/// would seal theirs mid-test. The env spellings are covered in
/// `encrypted_file::tests`.
#[test]
fn a_configured_file_key_seals_the_file_fallback_and_absorbs_the_plaintext() {
    let dir = TempDir::new().unwrap();
    let plaintext = dir.path().join("credentials.json");
    let sealed = dir.path().join("credentials.enc.json");
    std::fs::write(&plaintext, r#"{"openai":"legacy-secret"}"#).unwrap();
    let key = || Some(FileKey::new("deployment passphrase").unwrap());
    let resolve = |key: Option<FileKey>| {
        CredentialStore::resolve_with_key(
            SystemCredentialAccess::TestProcess,
            Some(&plaintext),
            key,
        )
        .map(|(store, reason)| ProviderCredentialStore::from_parts(store, reason))
        .unwrap()
    };

    let store = resolve(key());
    assert_eq!(store.backend(), CredentialBackend::EncryptedFile);
    assert!(store.backend().is_encrypted_at_rest());
    assert!(!store.backend().is_os_protected());
    assert_eq!(store.fallback_reason(), None);
    assert!(!plaintext.exists(), "the plaintext file must be removed");
    assert_eq!(
        store.get("openai").unwrap().as_deref(),
        Some("legacy-secret")
    );
    store.set("anthropic", "new-secret").unwrap();
    let on_disk = std::fs::read_to_string(&sealed).unwrap();
    assert!(
        !on_disk.contains("legacy-secret") && !on_disk.contains("new-secret"),
        "{on_disk}"
    );
    assert!(store.has_credential("anthropic").unwrap());

    // A second open with the same key reads what the first wrote.
    let reopened = resolve(key());
    assert_eq!(reopened.backend(), CredentialBackend::EncryptedFile);
    assert_eq!(
        reopened.get("anthropic").unwrap().as_deref(),
        Some("new-secret")
    );

    // No key: plaintext store, and the unreachable sealed file is named.
    let without_key = resolve(None);
    assert_eq!(without_key.backend(), CredentialBackend::File);
    let reason = without_key
        .fallback_reason()
        .expect("the sealed file is named");
    assert!(reason.contains(encrypted_file::FILE_KEY_ENV), "{reason}");
    assert!(reason.contains("credentials.enc.json"), "{reason}");
    assert_eq!(without_key.get("anthropic").unwrap(), None);

    // A keyring or disabled store is untouched by the key.
    let (disabled, _) =
        CredentialStore::resolve_with_key(SystemCredentialAccess::TestProcess, None, key())
            .unwrap();
    assert!(matches!(disabled, CredentialStore::Disabled));
}

/// The listing every `/keys list` surface renders names the sealed store.
#[test]
fn the_listing_names_the_sealed_file_backend() {
    let text = render_credential_listing(CredentialBackend::EncryptedFile, None, &[]);
    assert!(text.contains("sealed"), "{text}");
    assert!(text.contains(encrypted_file::FILE_KEY_ENV), "{text}");
    assert_eq!(CredentialBackend::EncryptedFile.id(), "encrypted-file");
}

#[test]
fn file_store_round_trips_values_sorted_by_account() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("credentials.json");
    let store = ProviderCredentialStore::file(path.clone());
    store.set("openai", "sk-openai").unwrap();
    store.set("anthropic", "sk-anthropic").unwrap();

    assert_eq!(
        store.list().unwrap(),
        vec!["anthropic".to_string(), "openai".to_string()]
    );
    assert_eq!(store.get("openai").unwrap(), Some("sk-openai".to_string()));

    store.delete("openai").unwrap();
    assert_eq!(store.get("openai").unwrap(), None);
    let raw = std::fs::read_to_string(path).unwrap();
    assert!(raw.contains("anthropic"));
    assert!(!raw.contains("sk-openai"));
}

/// The store answers presence from its account listing, and a write through
/// the same store is visible to the next answer.
///
/// The listing is what keeps the picker's per-provider sweep off the
/// Keychain read path; memoizing it must not turn a just-stored credential
/// into a missing one.
#[test]
fn presence_comes_from_the_account_listing_and_survives_a_write() {
    let dir = TempDir::new().unwrap();
    let store = ProviderCredentialStore::file(dir.path().join("credentials.json"));
    let reader = ProviderCredentialStore::file(dir.path().join("credentials.json"));
    store.set("openai", "sk-openai").unwrap();

    assert!(store.has_credential("openai").unwrap());
    // Memoized: ask twice, and a provider that is absent stays absent.
    assert!(store.has_credential("openai").unwrap());
    assert!(!store.has_credential("anthropic").unwrap());
    assert!(!reader.has_current_credential("anthropic").unwrap());

    store.set("anthropic", "sk-anthropic").unwrap();
    assert!(store.has_credential("anthropic").unwrap());
    assert!(reader.has_current_credential("anthropic").unwrap());

    store.delete("anthropic").unwrap();
    assert!(!store.has_credential("anthropic").unwrap());
    assert!(!reader.has_current_credential("anthropic").unwrap());
    assert!(store.has_credential("openai").unwrap());
}

/// A blank stored value is not a credential.
///
/// Preflight and the picker badge would otherwise report the provider
/// configured and the run would then fail at the provider with an auth
/// error, which is the trade this whole path exists to avoid.
#[test]
fn a_blank_stored_value_is_neither_writable_nor_present() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("credentials.json");
    let store = ProviderCredentialStore::file(path.clone());

    let refused = store
        .set("openai", "   ")
        .expect_err("a blank credential must not be written");
    assert_eq!(refused.kind(), io::ErrorKind::InvalidInput);

    // A blank that predates the guard — written straight into the backing
    // file — still must not read as present.
    std::fs::write(&path, br#"{"openai":"   ","anthropic":"sk-real"}"#).unwrap();
    let store = ProviderCredentialStore::file(path);
    assert!(!store.has_credential("openai").unwrap());
    assert!(store.has_credential("anthropic").unwrap());
}

/// A store that cannot be listed is asked once, not once per provider.
///
/// The picker asks `has_credential` for all 38 auth-required catalog
/// providers. Retrying an unreadable store per question would serve 38
/// consecutive lookup timeouts on one picker open, so the failure is
/// memoized like a success.
#[test]
fn an_unreadable_listing_is_memoized_rather_than_retried_per_account() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("credentials.json");
    // Invalid JSON: every listing attempt fails, and each one is a fresh
    // read of the backing file we can count.
    std::fs::write(&path, b"{not json").unwrap();
    let store = ProviderCredentialStore::file(path.clone());

    assert!(store.has_credential("openai").is_err());
    // Repair the file underneath the store. A cached failure must still be
    // the answer: if it were retried per account, this would now succeed
    // and the 38-provider sweep would have paid 38 separate reads.
    std::fs::write(&path, br#"{"openai":"sk-real"}"#).unwrap();
    assert!(
        store.has_credential("openai").is_err(),
        "the failed listing must be memoized, not retried per account"
    );

    // A fresh store is a fresh question, so the repair is not permanent.
    assert!(ProviderCredentialStore::file(path)
        .has_credential("openai")
        .unwrap());
}

/// An inert store holds nothing, so presence is `false` rather than an
/// error a caller might surface as a broken keychain.
#[test]
fn a_disabled_store_reports_no_credentials_present() {
    let _env = EnvGuard::new(&[SKIP_KEYCHAIN_ENV, CREDENTIAL_STORE_PATH_ENV]);
    let store = ProviderCredentialStore::new().unwrap();
    assert!(store.is_disabled());
    assert!(!store.has_credential("openai").unwrap());
}

#[test]
fn credential_operation_timeout_is_typed_and_bounded() {
    let work = burin_tui_util::test_gate::BlockedWork::new();
    let operation = Arc::clone(&work);
    let error = run_with_timeout(Duration::from_millis(10), move || {
        operation.enter_and_block();
        Ok(())
    })
    .unwrap_err();

    assert_eq!(error.kind(), io::ErrorKind::TimedOut);
    // Entry proves the bound was measured against a real operation; without it
    // "unfinished" would hold vacuously for work that never started.
    work.await_entry();
    work.assert_unfinished("the credential timeout must give up on its own bound");
    assert!(error.to_string().contains("credential lookup"));
    work.release();
}

/// Cross-surface parity with Swift's `KeychainCredentialStore.saveValue`. Both
/// writers must send the same class, service, and protection class; Swift's
/// `KeychainCredentialStoreTests` asserts the identical triple, so a change on
/// either side fails one of the two tests until the other follows (#7612).
#[cfg(target_os = "macos")]
#[test]
fn macos_keychain_writer_sends_the_swift_writers_attributes() {
    let pairs = super::macos_keychain::add_attribute_pairs("openai");
    for (key, value) in super::macos_keychain::WRITE_ATTRIBUTES {
        assert!(
            pairs.iter().any(|(k, v)| k == key && v == value),
            "missing {key}={value} in {pairs:?}"
        );
    }
    assert!(pairs.contains(&("acct".to_string(), "openai".to_string())));
    let protection: Vec<_> = pairs.iter().filter(|(k, _)| k == "pdmn").collect();
    assert_eq!(
        protection.len(),
        1,
        "exactly one protection class: {pairs:?}"
    );
}

#[cfg(unix)]
#[test]
fn file_store_uses_owner_only_permissions() {
    use std::os::unix::fs::PermissionsExt;

    let dir = TempDir::new().unwrap();
    let path = dir.path().join("nested").join("credentials.json");
    let store = ProviderCredentialStore::file(path.clone());
    store.set("openai", "sk-openai").unwrap();

    let dir_mode = std::fs::metadata(path.parent().unwrap())
        .unwrap()
        .permissions()
        .mode()
        & 0o777;
    let file_mode = std::fs::metadata(path).unwrap().permissions().mode() & 0o777;
    assert_eq!(dir_mode, 0o700);
    assert_eq!(file_mode, 0o600);
}

#[test]
fn corrupt_file_fails_closed_on_read() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("credentials.json");
    std::fs::write(&path, "not json").unwrap();
    let store = ProviderCredentialStore::file(path);
    assert_eq!(store.list().unwrap_err().kind(), io::ErrorKind::InvalidData);
}

#[test]
fn independent_file_store_instances_preserve_concurrent_accounts() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("credentials.json");
    let handles = (0..32)
        .map(|index| {
            let path = path.clone();
            std::thread::spawn(move || {
                ProviderCredentialStore::file(path)
                    .set(&format!("account-{index}"), &format!("value-{index}"))
                    .unwrap();
            })
        })
        .collect::<Vec<_>>();
    for handle in handles {
        handle.join().unwrap();
    }

    let store = ProviderCredentialStore::file(path.clone());
    let accounts = store.list().unwrap();
    assert_eq!(accounts.len(), 32);
    for index in 0..32 {
        assert_eq!(
            store.get(&format!("account-{index}")).unwrap(),
            Some(format!("value-{index}"))
        );
    }
    assert!(path.with_extension("json.lock.sqlite3").exists());
}

#[test]
fn malformed_file_store_is_not_silently_overwritten() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("credentials.json");
    std::fs::write(&path, "{partial").unwrap();
    let store = ProviderCredentialStore::file(path.clone());

    let error = store.set("must-not-replace", "secret").unwrap_err();
    assert_eq!(error.kind(), io::ErrorKind::InvalidData);
    assert_eq!(std::fs::read_to_string(path).unwrap(), "{partial");
}

#[test]
fn refresh_single_flight_runs_refresh_once_under_contention() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Arc;

    let dir = TempDir::new().unwrap();
    let store = ProviderCredentialStore::file(dir.path().join("credentials.json"));
    store.set("github", "expired").unwrap();

    let refresh_calls = Arc::new(AtomicUsize::new(0));
    let handles: Vec<_> = (0..8)
        .map(|_| {
            let store = store.clone();
            let refresh_calls = refresh_calls.clone();
            std::thread::spawn(move || {
                store
                    .refresh_single_flight(
                        "github",
                        |value| value == "expired",
                        || {
                            refresh_calls.fetch_add(1, Ordering::SeqCst);
                            Ok("fresh".to_string())
                        },
                    )
                    .unwrap()
            })
        })
        .collect();

    for handle in handles {
        // Every racer ends up with the same fresh credential.
        assert_eq!(handle.join().unwrap(), "fresh");
    }
    // Exactly one of the eight actually contacted the provider; the rest
    // observed the peer's fresh value inside the lock.
    assert_eq!(refresh_calls.load(Ordering::SeqCst), 1);
    assert_eq!(store.get("github").unwrap().as_deref(), Some("fresh"));
}

/// An in-memory stand-in for Secret Service / Credential Manager.
///
/// It records the accounts it holds and can be told to fail, which is what
/// makes the Linux and Windows behavior assertable from a macOS host.
#[derive(Default)]
struct MockKeyring {
    secrets: std::sync::Mutex<BTreeMap<String, String>>,
    fail_on_set: bool,
}

impl MockKeyring {
    fn shared() -> Arc<Self> {
        Arc::new(Self::default())
    }

    fn failing() -> Arc<Self> {
        Arc::new(Self {
            secrets: std::sync::Mutex::new(BTreeMap::new()),
            fail_on_set: true,
        })
    }

    fn snapshot(&self) -> BTreeMap<String, String> {
        self.secrets.lock().unwrap().clone()
    }
}

impl KeyringBackend for MockKeyring {
    fn get(&self, account: &str) -> io::Result<Option<String>> {
        Ok(self.secrets.lock().unwrap().get(account).cloned())
    }

    fn set(&self, account: &str, value: &str) -> io::Result<()> {
        if self.fail_on_set {
            return Err(io::Error::other("mock keyring is locked"));
        }
        self.secrets
            .lock()
            .unwrap()
            .insert(account.to_string(), value.to_string());
        Ok(())
    }

    fn delete(&self, account: &str) -> io::Result<()> {
        self.secrets.lock().unwrap().remove(account);
        Ok(())
    }
}

fn keyring_store(dir: &TempDir, keyring: Arc<dyn KeyringBackend>) -> ProviderCredentialStore {
    ProviderCredentialStore::from_parts(
        CredentialStore::Keyring(KeyringStore::new(
            keyring,
            dir.path().join("credential-accounts.json"),
        )),
        None,
    )
}

/// Backend selection, both directions, from an explicit probe. On a macOS
/// workstation the ambient probe can only ever produce one of these.
#[test]
fn a_reachable_keyring_is_selected_and_an_unreachable_one_falls_back_to_the_file() {
    let dir = TempDir::new().unwrap();
    let file = dir.path().join("credentials.json");
    let index = dir.path().join("credential-accounts.json");

    let (store, reason) =
        durable_store_from_keyring_probe(Ok(MockKeyring::shared()), file.clone(), index.clone());
    assert!(matches!(store, CredentialStore::Keyring(_)));
    assert_eq!(reason, None);

    let (store, reason) = durable_store_from_keyring_probe(
        Err("no system keyring available: dbus session bus not found".to_string()),
        file.clone(),
        index,
    );
    assert!(matches!(store, CredentialStore::File(path) if path == file));
    // The degrade is reported, not silent, and the reason is the keyring
    // error rather than anything derived from a credential.
    assert_eq!(
        reason.as_deref(),
        Some("no system keyring available: dbus session bus not found")
    );
}

/// The typed field diagnostics print. A file fallback must be visible as a
/// fact, including the reason.
#[test]
fn the_active_backend_is_reported_as_a_typed_field() {
    let dir = TempDir::new().unwrap();

    let keyring = keyring_store(&dir, MockKeyring::shared());
    assert_eq!(keyring.backend(), CredentialBackend::SystemKeyring);
    assert_eq!(keyring.backend().id(), "system-keyring");
    assert!(keyring.backend().is_os_protected());
    assert_eq!(keyring.fallback_reason(), None);

    let (store, reason) = durable_store_from_keyring_probe(
        Err("no system keyring available: no such interface".to_string()),
        dir.path().join("credentials.json"),
        dir.path().join("credential-accounts.json"),
    );
    let fallback = ProviderCredentialStore::from_parts(store, reason);
    assert_eq!(fallback.backend(), CredentialBackend::File);
    assert!(!fallback.backend().is_os_protected());
    assert!(fallback
        .fallback_reason()
        .expect("a file fallback must say why")
        .contains("no system keyring available"));

    let disabled = ProviderCredentialStore::from_parts(CredentialStore::Disabled, None);
    assert_eq!(disabled.backend(), CredentialBackend::Disabled);
}

#[test]
fn keyring_store_round_trips_values_and_lists_them_from_the_account_index() {
    let dir = TempDir::new().unwrap();
    let keyring = MockKeyring::shared();
    let store = keyring_store(&dir, keyring.clone());

    store.set("openai", "sk-openai").unwrap();
    store.set("anthropic", "sk-anthropic").unwrap();

    assert_eq!(
        store.list().unwrap(),
        vec!["anthropic".to_string(), "openai".to_string()]
    );
    assert_eq!(store.get("openai").unwrap(), Some("sk-openai".to_string()));

    store.delete("openai").unwrap();
    assert_eq!(store.get("openai").unwrap(), None);
    assert_eq!(store.list().unwrap(), vec!["anthropic".to_string()]);
    assert_eq!(
        keyring.snapshot().keys().collect::<Vec<_>>(),
        vec!["anthropic"]
    );
}

/// The negative control for the whole change: while a keyring is active, no
/// credential value may reach a file. The index beside it is checked too —
/// it must carry the account name and nothing else.
#[test]
fn an_active_keyring_writes_no_secret_to_any_file() {
    let dir = TempDir::new().unwrap();
    let keyring = MockKeyring::shared();
    let store = keyring_store(&dir, keyring.clone());

    store.set("openai", "sk-secret-value").unwrap();

    // Positive control first: the secret really did land somewhere, so an
    // empty disk below cannot pass for the wrong reason.
    assert_eq!(
        keyring.snapshot().get("openai").map(String::as_str),
        Some("sk-secret-value")
    );
    assert!(!dir.path().join("credentials.json").exists());
    for entry in std::fs::read_dir(dir.path()).unwrap() {
        let path = entry.unwrap().path();
        let bytes = std::fs::read(&path).unwrap_or_default();
        assert!(
            !String::from_utf8_lossy(&bytes).contains("sk-secret-value"),
            "{} holds the secret value",
            path.display()
        );
    }
    let index = std::fs::read_to_string(dir.path().join("credential-accounts.json")).unwrap();
    assert!(index.contains("openai"));
}

/// Migration moves the legacy file's secrets into the keyring, removes the
/// file, and is a no-op the second time.
#[test]
fn migration_moves_file_secrets_into_the_keyring_and_removes_the_file() {
    let dir = TempDir::new().unwrap();
    let file = dir.path().join("credentials.json");
    let index = dir.path().join("credential-accounts.json");
    ProviderCredentialStore::file(file.clone())
        .set("openai", "sk-legacy")
        .unwrap();
    ProviderCredentialStore::file(file.clone())
        .set("anthropic", "sk-legacy-anthropic")
        .unwrap();
    assert!(file.exists());

    let keyring = MockKeyring::shared();
    let (store, reason) =
        durable_store_from_keyring_probe(Ok(keyring.clone()), file.clone(), index.clone());
    let store = ProviderCredentialStore::from_parts(store, reason);

    assert_eq!(store.backend(), CredentialBackend::SystemKeyring);
    assert_eq!(
        keyring.snapshot().get("openai").map(String::as_str),
        Some("sk-legacy")
    );
    assert!(!file.exists(), "the legacy credential file must be removed");
    assert_eq!(
        store.list().unwrap(),
        vec!["anthropic".to_string(), "openai".to_string()]
    );

    // Idempotent: resolving again with the file already gone changes
    // nothing and still selects the keyring.
    let (second, reason) =
        durable_store_from_keyring_probe(Ok(keyring.clone()), file.clone(), index);
    assert!(matches!(second, CredentialStore::Keyring(_)));
    assert_eq!(reason, None);
    assert_eq!(keyring.snapshot().len(), 2);
}

/// Fail-closed: a keyring that refuses the write must leave the legacy file
/// intact and hand the caller back the file store, rather than losing the
/// credential to a half-finished move.
#[test]
fn a_failing_keyring_leaves_the_legacy_file_intact_and_reports_the_fallback() {
    let dir = TempDir::new().unwrap();
    let file = dir.path().join("credentials.json");
    ProviderCredentialStore::file(file.clone())
        .set("openai", "sk-legacy")
        .unwrap();

    let (store, reason) = durable_store_from_keyring_probe(
        Ok(MockKeyring::failing()),
        file.clone(),
        dir.path().join("credential-accounts.json"),
    );
    let store = ProviderCredentialStore::from_parts(store, reason);

    assert_eq!(store.backend(), CredentialBackend::File);
    assert!(store
        .fallback_reason()
        .expect("the fallback must say why")
        .contains("keyring migration failed"));
    assert!(file.exists());
    assert_eq!(store.get("openai").unwrap(), Some("sk-legacy".to_string()));
}

/// A keyring error on the ordinary write path is surfaced, never swallowed
/// into a silent success that would lose the user's key.
#[test]
fn a_keyring_write_error_is_not_swallowed() {
    let dir = TempDir::new().unwrap();
    let store = keyring_store(&dir, MockKeyring::failing());
    let error = store.set("openai", "sk-value").unwrap_err();
    assert!(error.to_string().contains("mock keyring is locked"));
    assert!(!dir.path().join("credential-accounts.json").exists());
}

/// A **reachable but locked** Secret Service: `store_status` succeeds and
/// reads answer, but the first write blocks forever on an unlock prompt
/// that a headless session will never answer.
///
/// This is the shape that hangs, and the shape a plain `fail_on_set` mock
/// cannot express: an error returns, a block does not.
struct LockedKeyring {
    set_calls: Arc<std::sync::atomic::AtomicUsize>,
    prompt: Arc<burin_tui_util::test_gate::BlockedWork>,
}

impl LockedKeyring {
    fn shared() -> (
        Arc<Self>,
        Arc<std::sync::atomic::AtomicUsize>,
        Arc<burin_tui_util::test_gate::BlockedWork>,
    ) {
        let set_calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let prompt = burin_tui_util::test_gate::BlockedWork::new();
        (
            Arc::new(Self {
                set_calls: Arc::clone(&set_calls),
                prompt: Arc::clone(&prompt),
            }),
            set_calls,
            prompt,
        )
    }
}

impl KeyringBackend for LockedKeyring {
    fn get(&self, _account: &str) -> io::Result<Option<String>> {
        // A locked collection still answers reads.
        Ok(None)
    }

    fn set(&self, _account: &str, _value: &str) -> io::Result<()> {
        self.set_calls
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        // Stands in for "waiting on an unlock prompt nobody will answer".
        // The caller must come back while this is still parked; the test
        // releases it afterwards so the detached worker exits.
        self.prompt.enter_and_block();
        Ok(())
    }

    fn delete(&self, _account: &str) -> io::Result<()> {
        Ok(())
    }
}

/// The falsifier for the real defect: a locked keyring must
/// bound the write, degrade to the file store with a stated reason, and
/// leave the legacy file intact — not hang `ProviderCredentialStore::new()`
/// and, through it, TUI startup.
///
/// Remove the `TimeoutKeyring::wrap` in `durable_store_from_keyring_probe`
/// and this test does not fail with a bad value; it never returns.
#[test]
fn a_locked_keyring_bounds_the_write_and_falls_back_to_the_file() {
    let dir = TempDir::new().unwrap();
    let file = dir.path().join("credentials.json");
    ProviderCredentialStore::file(file.clone())
        .set("openai", "sk-legacy")
        .unwrap();

    let (locked, set_calls, prompt) = LockedKeyring::shared();
    let (store, reason) = durable_store_from_keyring_probe_with(
        Ok(locked),
        file.clone(),
        dir.path().join("credential-accounts.json"),
        Duration::from_millis(50),
    );
    let store = ProviderCredentialStore::from_parts(store, reason);

    // The timeout includes worker scheduling. Wait for the detached worker's
    // actual entry before inspecting its count, even when startup took longer
    // than the bound. This proves the write without racing the worker.
    prompt.await_entry();
    assert_eq!(
        set_calls.load(std::sync::atomic::Ordering::SeqCst),
        1,
        "the locked keyring must have been written to"
    );
    prompt.assert_unfinished("selection must give up on the unlock prompt, not wait it out");
    assert_eq!(store.backend(), CredentialBackend::File);
    let reason = store.fallback_reason().expect("the fallback must say why");
    assert!(
        reason.contains("keyring migration failed") && reason.contains("did not finish"),
        "the reason must name the timeout, got: {reason}"
    );
    // Fail-closed: the secret is still exactly where it was.
    assert!(file.exists());
    assert_eq!(store.get("openai").unwrap(), Some("sk-legacy".to_string()));
    prompt.release();
}

/// Negative control for the bound: the same seam, the same short timeout,
/// a keyring that answers. If this went red the test above would prove only
/// that everything times out.
#[test]
fn a_responsive_keyring_is_not_tripped_by_the_bound() {
    let dir = TempDir::new().unwrap();
    let file = dir.path().join("credentials.json");
    ProviderCredentialStore::file(file.clone())
        .set("openai", "sk-legacy")
        .unwrap();

    let keyring = MockKeyring::shared();
    let (store, reason) = durable_store_from_keyring_probe_with(
        Ok(keyring.clone()),
        file.clone(),
        dir.path().join("credential-accounts.json"),
        Duration::from_millis(50),
    );

    assert!(matches!(store, CredentialStore::Keyring(_)));
    assert_eq!(reason, None);
    assert_eq!(
        keyring.snapshot().get("openai").map(String::as_str),
        Some("sk-legacy")
    );
    assert!(!file.exists());
}

/// The bound covers the ordinary `/keys set` path too, not just startup
/// migration: a locked keyring returns a timeout instead of wedging the
/// surface that called it.
#[test]
fn a_locked_keyring_bounds_an_ordinary_set() {
    let dir = TempDir::new().unwrap();
    let file = dir.path().join("credentials.json");
    let (locked, _, prompt) = LockedKeyring::shared();
    let (store, _) = durable_store_from_keyring_probe_with(
        Ok(locked),
        file,
        dir.path().join("credential-accounts.json"),
        Duration::from_millis(50),
    );

    let error = ProviderCredentialStore::from_parts(store, None)
        .set("openai", "sk-value")
        .expect_err("a locked keyring must not report a stored credential");

    assert_eq!(error.kind(), io::ErrorKind::TimedOut);
    prompt.await_entry();
    prompt.assert_unfinished("/keys set must return on its own bound, not wedge on the prompt");
    prompt.release();
}

#[test]
fn refresh_single_flight_skips_refresh_when_not_stale() {
    let dir = TempDir::new().unwrap();
    let store = ProviderCredentialStore::file(dir.path().join("credentials.json"));
    store.set("github", "fresh").unwrap();
    let value = store
        .refresh_single_flight("github", |v| v == "expired", || panic!("must not refresh"))
        .unwrap();
    assert_eq!(value, "fresh");
}
