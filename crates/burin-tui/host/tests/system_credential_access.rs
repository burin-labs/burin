//! The credential policy, asserted from the shape the unit tests cannot see.
//!
//! An integration-test binary links `burin-tui-host` compiled *without*
//! `cfg(test)`, and never runs Burin's `main`, so nothing here declares the
//! process to be Burin and the credential store must stay closed. That is also
//! where the exposure in bc#6327 lives: the hundreds of `App::new*` call sites
//! in `app/tests/` reach `ProviderCredentialStore::new` from exactly this kind
//! of binary.

use burin_tui_host::ProviderCredentialStore;
use burin_tui_util::test_env::EnvGuard;

#[test]
fn an_integration_test_binary_resolves_an_inert_default_credential_store() {
    // Clearing them all is the anti-vacuous guard: the store cannot come back
    // disabled because the developer's shell happened to carry
    // `BURIN_SKIP_KEYCHAIN`, and it cannot come back file-backed because of an
    // ambient `BURIN_CREDENTIAL_STORE_PATH`.
    let _env = EnvGuard::new(&[
        "BURIN_SKIP_KEYCHAIN",
        "BURIN_TEST_KEYCHAIN",
        "BURIN_CREDENTIAL_STORE_PATH",
        "NEXTEST",
    ]);

    let store =
        ProviderCredentialStore::new().expect("resolve the process default credential store");
    assert!(
        store.is_disabled(),
        "an integration-test binary must not resolve a durable credential store; \
         it would read and write the developer's real credentials ({:?})",
        std::env::current_exe()
    );
    // Inert, not merely non-keychain: no account is visible and no name is
    // reported from the developer's store.
    assert!(store.list().expect("list an inert store").is_empty());
}
