//! The one owner of process-global environment mutation in this crate's tests.
//!
//! Cargo runs every `#[test]` in this crate inside a single process, several at
//! a time. `std::env` is process-global, so two tests that touch the same
//! variable are sharing one mutable cell rather than holding two fixtures. A
//! test that saves and restores its own variables is still wrong if it does not
//! also exclude the others while it runs: the sibling reads the value mid-flight
//! and takes a branch the test never intended.
//!
//! That is not hypothetical here. `mcp_secrets` had a second, private copy of
//! this guard that restored faithfully but took no lock, so the test that
//! publishes `BURIN_MCP_CLIENT_SECRET_STORE_PATH` leaked it into the test that
//! asserts a disabled keychain refuses writes. The refusal test then took the
//! file branch, accepted the write it exists to refuse, and clobbered the other
//! test's store file on the way out. Both tests failed, with mirrored symptoms,
//! from one cause.
//!
//! So the rule is structural, not advisory: this module owns the lock, the
//! save/restore, and the mutation, and
//! [`process_environment_mutation_has_exactly_one_owner`] fails the build if any
//! other file in the crate reaches for `std::env::set_var` or
//! `std::env::remove_var` directly.

pub(crate) use burin_tui_util::test_env::EnvGuard;

/// The environment inputs that decide which credential store a responder opens.
///
/// `ProviderCredentialStore::resolve` reads them on EVERY `credentials.*` call,
/// not once per responder, and `BURIN_SKIP_KEYCHAIN` outranks even an explicit
/// file path. A test that sets and then reads back a credential without holding
/// the environment lock can therefore have a sibling's guard flip the store to
/// the inert one between its two calls: `set` and `list` succeed against the
/// file, then `get` reads `null` (bc#12070). Hold this for any test that goes
/// through `credentials.*` or the protected-profile key store.
pub(crate) fn credential_store_resolution() -> EnvGuard {
    EnvGuard::new(&[
        "BURIN_SKIP_KEYCHAIN",
        "BURIN_TEST_KEYCHAIN",
        "BURIN_CREDENTIAL_STORE_PATH",
        "BURIN_CREDENTIAL_FILE_KEY",
        "BURIN_CREDENTIAL_FILE_KEY_FILE",
    ])
}

/// Keeps [`EnvGuard`] the only owner.
///
/// Without this, the fix for the `mcp_secrets` race is a convention, and the
/// defect it fixed arrived precisely because a second module wrote its own
/// guard rather than reaching for the crate's. The check is deliberately blunt:
/// it reads this crate's sources and fails on any direct environment mutation
/// outside this file, in test code and production code alike.
#[test]
fn process_environment_mutation_has_exactly_one_owner() {
    const MUTATORS: [&str; 2] = ["env::set_var", "env::remove_var"];
    let src = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let owner = src.join("tests").join("test_env.rs");

    let mut offenders = Vec::new();
    let mut scanned = 0usize;
    let mut queue = vec![src.clone()];
    while let Some(dir) = queue.pop() {
        for entry in std::fs::read_dir(&dir).expect("read crate source directory") {
            let path = entry.expect("read source entry").path();
            if path.is_dir() {
                queue.push(path);
                continue;
            }
            if path.extension().and_then(|ext| ext.to_str()) != Some("rs") || path == owner {
                continue;
            }
            scanned += 1;
            let text = std::fs::read_to_string(&path).expect("read source file");
            for (number, line) in text.lines().enumerate() {
                if MUTATORS.iter().any(|needle| line.contains(needle)) {
                    let relative = path.strip_prefix(&src).unwrap_or(&path);
                    offenders.push(format!("{}:{}", relative.display(), number + 1));
                }
            }
        }
    }

    // A census that scanned nothing would report a clean crate, which reads
    // exactly like a crate with one owner.
    assert!(
        scanned > 10,
        "the census only scanned {scanned} source files, so a clean result \
         proves nothing about this crate"
    );
    assert!(
        offenders.is_empty(),
        "these lines mutate the process environment outside `test_env.rs`, so \
         they run unserialized against every other test in this binary and can \
         hand a sibling test a value it never asked for. Take an `EnvGuard` and \
         call `set`/`remove` on it instead: {offenders:?}"
    );
}
