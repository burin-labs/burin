//! Whether this process may reach a durable credential store at all, and where
//! a hermetic run may point it.
//!
//! The Rust projection of Swift's `SystemCredentialAccessPolicy`
//! (`Sources/BurinCore/Platform/SystemCredentialAccessPolicy.swift`), which is
//! the reference implementation. Split out of the parent module because it is
//! the one owner of that policy: the parent asks it a question and does not
//! re-derive the answer.

use std::path::{Path, PathBuf};

pub(crate) const SKIP_KEYCHAIN_ENV: &str = "BURIN_SKIP_KEYCHAIN";
/// Swift's `SystemCredentialAccessPolicy.testOptInEnvironmentKey`: the one way
/// a test process asks for the real operating-system credential store back.
pub(crate) const TEST_KEYCHAIN_OPT_IN_ENV: &str = "BURIN_TEST_KEYCHAIN";
/// cargo-nextest exports this into every test process it runs.
const NEXTEST_ENV: &str = "NEXTEST";
pub(crate) const CREDENTIAL_STORE_PATH_ENV: &str = "BURIN_CREDENTIAL_STORE_PATH";

/// `BURIN_CREDENTIAL_STORE_PATH` exists so a hermetic run can keep provider
/// credentials out of the login Keychain and out of the developer's real
/// `~/.config/burin/credentials.json`. It is a test-only fixture: nothing in the
/// product, the eval harness, or the release lanes sets it.
///
/// Honoring it in a shipped binary would let anything that can put a variable in
/// this process's environment — a hostile subprocess, or a `.env` a cloned
/// repository carries — decide where every provider credential is read from and
/// written to. It now sits behind the same gate the permission policy
/// and the hooks settings path already use.
///
/// Written as a pure function of explicit inputs so the release direction can be
/// asserted: the ambient answer cannot be, because every test binary is a debug
/// build.
pub(crate) fn credential_store_override_for(
    configured: Option<&std::ffi::OsStr>,
    allow_test_only_overrides: bool,
) -> Option<PathBuf> {
    if !allow_test_only_overrides {
        return None;
    }
    configured.map(PathBuf::from)
}
/// How this process may reach a durable credential store.
///
/// The Rust projection of Swift's `SystemCredentialAccessPolicy`
/// (`Sources/BurinCore/Platform/SystemCredentialAccessPolicy.swift`), which is
/// the reference implementation. Both surfaces deny a test process by default
/// because a test's ad-hoc signature changes between builds and can trigger
/// login-Keychain ACL prompts — and because a test must not read or write the
/// developer's real credentials.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum SystemCredentialAccess {
    /// `BURIN_SKIP_KEYCHAIN` opted this process out of durable storage
    /// entirely, so even an explicitly supplied file store stays inert.
    SkippedByEnvironment,
    /// A test process, with no `BURIN_TEST_KEYCHAIN` opt-in. It may not touch
    /// the operating-system credential store or the developer's default
    /// credentials file. An explicitly supplied file store is still fine: it
    /// never leaves the path the caller named.
    TestProcess,
    Allowed,
}

/// One owner for "may this process touch the operating-system credential
/// store". Every keychain-backed seam in this crate routes through it so a
/// caller cannot opt one store out and leave a sibling reaching for the
/// login Keychain, which is what `mcp_secrets` used to do.
pub(crate) fn keychain_disabled() -> bool {
    system_credential_access() != SystemCredentialAccess::Allowed
}

/// The policy applied to this process's ambient inputs.
pub(crate) fn system_credential_access() -> SystemCredentialAccess {
    system_credential_access_for(
        std::env::var(SKIP_KEYCHAIN_ENV).ok().as_deref(),
        std::env::var(TEST_KEYCHAIN_OPT_IN_ENV).ok().as_deref(),
        in_test_process(),
    )
}

/// The decision itself, separated from where the inputs come from, so a test
/// can assert the policy — including the production, *not*-a-test branch that
/// this process can never observe about itself — without mutating
/// process-global environment that sibling tests are concurrently reading.
///
/// Term for term with Swift's `isDisabled`: skip flag first, then the test
/// process unless the opt-in flag says otherwise.
pub(crate) fn system_credential_access_for(
    skip: Option<&str>,
    test_opt_in: Option<&str>,
    test_process: bool,
) -> SystemCredentialAccess {
    if environment_flag_enabled(skip) {
        return SystemCredentialAccess::SkippedByEnvironment;
    }
    if test_process && !environment_flag_enabled(test_opt_in) {
        return SystemCredentialAccess::TestProcess;
    }
    SystemCredentialAccess::Allowed
}

/// Swift's `BurinEnvironmentFlag.isEnabled`: the one truthiness rule both
/// surfaces apply to a Burin environment flag.
fn environment_flag_enabled(value: Option<&str>) -> bool {
    value.is_some_and(|value| {
        matches!(
            value.trim().to_ascii_lowercase().as_str(),
            "1" | "true" | "yes" | "on"
        )
    })
}

/// Whether this process is a Rust test binary.
///
/// Swift gets one exact signal for this (an XCTest process name or the XCTest
/// environment keys). Rust has no single equivalent, so the deliberate
/// substitute is the union of the signals that are exact *in the production
/// direction* — each is true only inside a test binary, never for an installed
/// build or `cargo run`:
///
/// * `cfg!(test)` covers this crate's own unit tests exactly. On its own it is
///   not enough: an integration-test binary links this crate compiled
///   *without* `cfg(test)`, and that is where most of the exposure is
///   (hundreds of `App::new*` call sites in `app/tests/`).
/// * `NEXTEST` covers every shape under cargo-nextest, the dev runner.
/// * A `deps` parent directory covers `cargo test`, which is what CI runs.
///   Cargo builds and runs every test binary — unit and integration, plain
///   `cargo test` and nextest alike — from `<target-dir>/<profile>/deps/`,
///   including when `CARGO_TARGET_DIR` moves that tree elsewhere. A `cargo
///   run` build is `<target-dir>/<profile>/<name>` and an installed binary
///   lives outside a build tree; neither has a `deps` parent.
///
/// A false positive here would silently cut a real user off from stored
/// credentials, so `BURIN_TEST_KEYCHAIN=1` — Swift's own escape hatch — turns
/// the whole term back off.
fn in_test_process() -> bool {
    cfg!(test)
        || std::env::var_os(NEXTEST_ENV).is_some()
        || executable_is_test_binary(std::env::current_exe().ok().as_deref())
}

/// The path-shaped half of [`in_test_process`], taking the executable path so
/// both directions are testable from a single process.
fn executable_is_test_binary(executable: Option<&Path>) -> bool {
    executable
        .and_then(Path::parent)
        .and_then(Path::file_name)
        .is_some_and(|directory| directory == "deps")
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The decision, both directions, from explicit inputs.
    ///
    /// The non-test branch is the one that matters: "am I a test process" is
    /// trivially true of the process running this assertion, so an ambient-only
    /// test could pass while the production path had no policy at all. These
    /// cases pin `Allowed` for a non-test process and for an opted-in test
    /// process, which is what stops the term from being a blanket deny.
    #[test]
    fn system_credential_access_denies_a_test_process_and_allows_production() {
        use SystemCredentialAccess::{Allowed, SkippedByEnvironment, TestProcess};

        // The defect this closes: a test process, no flags at all.
        assert_eq!(system_credential_access_for(None, None, true), TestProcess);
        // Positive control: outside a test process the same inputs allow the
        // operating-system credential store.
        assert_eq!(system_credential_access_for(None, None, false), Allowed);
        // Swift's opt-in hands the keychain back to a test that wants it.
        assert_eq!(system_credential_access_for(None, Some("1"), true), Allowed);
        assert_eq!(
            system_credential_access_for(None, Some("on"), true),
            Allowed
        );
        // A malformed or negative opt-in leaves the denial standing.
        assert_eq!(
            system_credential_access_for(None, Some("maybe"), true),
            TestProcess
        );
        assert_eq!(
            system_credential_access_for(None, Some("0"), true),
            TestProcess
        );
        assert_eq!(
            system_credential_access_for(None, Some(""), true),
            TestProcess
        );
        // The skip flag keeps its own verdict, and it outranks the opt-in.
        assert_eq!(
            system_credential_access_for(Some("1"), None, false),
            SkippedByEnvironment
        );
        assert_eq!(
            system_credential_access_for(Some(" YES "), Some("1"), true),
            SkippedByEnvironment
        );
        assert_eq!(
            system_credential_access_for(Some("0"), None, false),
            Allowed
        );
    }

    /// The runtime half of the test-process term, both directions. A false
    /// positive here would cut a real user off from stored credentials, so the
    /// production shapes are asserted as explicitly as the test ones.
    #[test]
    fn only_a_cargo_test_binary_path_reads_as_a_test_process() {
        // `cargo test` / nextest, in-checkout and under a lane-local
        // `CARGO_TARGET_DIR` that is not named `target`.
        assert!(executable_is_test_binary(Some(Path::new(
            "/repo/target/debug/deps/burin_tui_host-1a2b3c4d"
        ))));
        assert!(executable_is_test_binary(Some(Path::new(
            "/tmp/lane-cache/release/deps/local_subsystems-9f8e7d6c"
        ))));
        // `cargo run`, a release build, and an installed binary.
        assert!(!executable_is_test_binary(Some(Path::new(
            "/repo/target/debug/burin"
        ))));
        assert!(!executable_is_test_binary(Some(Path::new(
            "/repo/target/release/burin"
        ))));
        assert!(!executable_is_test_binary(Some(Path::new(
            "/usr/local/bin/burin"
        ))));
        assert!(!executable_is_test_binary(Some(Path::new(
            "/opt/homebrew/bin/burin"
        ))));
        // A `deps` component that is not the parent directory is not a test
        // binary either.
        assert!(!executable_is_test_binary(Some(Path::new(
            "/repo/deps/bin/burin"
        ))));
        assert!(!executable_is_test_binary(None));
    }
}
