//! ONE owner for "this test mutates the process environment".
//!
//! Environment variables are process-global and the test runner runs threads in
//! parallel, so two tests that touch the same variable interleave and each one
//! measures the other's setup. The fix is a guard that takes a shared lock,
//! records what it is about to disturb, and puts it back on drop.
//!
//! # Why this is shared rather than per-crate
//!
//! Nine crates had written their own copy of that guard, and the copies
//! disagreed in ways that mattered:
//!
//! * The `engine` integration harness took **no lock at all**, so its env
//!   mutations raced every other test in the same binary.
//! * `headless` had **three separate guards with three separate locks** inside
//!   one test binary. A lock only excludes the tests that take *that* lock, so
//!   two tests using different guards mutated the environment concurrently and
//!   the guard bought nothing.
//!
//! A lock is only worth anything when every writer takes the same one. That is
//! a property no per-crate copy can have, so the guard belongs here — one lock,
//! one binary, every crate.
//!
//! # Declared keys
//!
//! [`EnvGuard::new`] takes every key the test intends to touch, including keys
//! it only wants *absent*, and clears them so the test starts from a known
//! state. [`EnvGuard::set`] and [`EnvGuard::remove`] refuse an undeclared key,
//! because a key the guard never saved is a key it cannot restore.

use std::cell::Cell;
use std::ffi::{OsStr, OsString};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard, OnceLock};

/// The one lock every environment-mutating test in a binary takes.
static ENVIRONMENT: Mutex<()> = Mutex::new(());

thread_local! {
    /// Whether THIS thread already holds [`ENVIRONMENT`].
    ///
    /// A `std::sync::Mutex` is not reentrant, so a thread that takes the lock
    /// and then takes it again hangs forever with no output. A hang is the
    /// worst failure a test suite can have: it reads as "still running" and
    /// burns the CI timeout. [`EnvGuard`] therefore nests instead of locking
    /// again, and the one remaining way to reach the deadlock — calling
    /// [`lock`] twice — panics immediately with the fix in the message.
    static HELD: Cell<bool> = const { Cell::new(false) };
}

/// Take the lock, refusing a second take on a thread that already holds it.
fn acquire_exclusive() -> MutexGuard<'static, ()> {
    assert!(
        !HELD.with(Cell::get),
        "this thread already holds the environment lock. lock() takes it \
         exclusively: hold the one you already have, or build an EnvGuard, \
         which nests under it."
    );
    let guard = ENVIRONMENT
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    HELD.with(|held| held.set(true));
    guard
}

/// Take the lock unless this thread already holds it.
///
/// `None` means "a caller further up this thread owns the lock and will release
/// it", which is what lets a test seed a value the guard is meant to displace
/// without ever writing to the process environment unlocked.
fn acquire_nested() -> Option<MutexGuard<'static, ()>> {
    if HELD.with(Cell::get) {
        return None;
    }
    Some(acquire_exclusive())
}

fn release() {
    HELD.with(|held| held.set(false));
}

/// The configuration every test-spawned `git` reads instead of the developer's
/// own. It holds one setting: a commit otherwise starts Git's own clean-up in
/// the background, which writes below `.git` while a test compares files.
///
/// Created once per process and left behind, because it is a tiny file in
/// the OS temporary directory and removing it would race a `git` that has
/// already been handed the path.
static ISOLATED_GIT_CONFIG: OnceLock<PathBuf> = OnceLock::new();

fn isolated_git_config() -> &'static Path {
    ISOLATED_GIT_CONFIG.get_or_init(|| {
        let path =
            std::env::temp_dir().join(format!("burin-test-git-config-{}", std::process::id()));
        std::fs::write(&path, "[maintenance]\n\tauto = false\n")
            .expect("write the isolated git configuration");
        path
    })
}

/// The environment a test that reaches `git` needs.
///
/// A test that shells out to `git` without this reads whatever the developer
/// or the fleet has configured globally, which makes it an ambient-configuration
/// test: it measures the machine as much as the code. Two failures forced this,
/// and they are the same defect seen twice. A global `core.hooksPath` installs
/// a `pre-push` hook into every repository on the machine including a brand new
/// temporary one, so `git lfs install --local` refuses to overwrite a hook the
/// test never wrote. A global `filter.<name>` entry appears in the content
/// filters the checkpoint's bypass enumerates, so a test asserting that nobody
/// configured a driver finds one.
///
/// The isolation is for the whole PROCESS, not for a command the test builds,
/// and that is the point. Most `git` invocations under test are spawned by the
/// production code the test is exercising, which the test cannot reach and
/// must not have to: a helper that only isolates the fixture's own commands
/// leaves the code under test reading the machine, which is where this was
/// found. Environment variables are process-global, so this returns the
/// [`EnvGuard`] that serializes and restores them — hold it for the test.
///
/// The keys are not interchangeable, and there are more of them than the two a
/// first attempt reaches for. `GIT_CONFIG_GLOBAL` replaces `~/.gitconfig` (and
/// the XDG copy) and `GIT_CONFIG_SYSTEM` the system file, `GIT_CONFIG_NOSYSTEM`
/// suppresses the system file that `GIT_CONFIG_GLOBAL` says nothing about, and
/// `GIT_CONFIG_COUNT` and `GIT_CONFIG_PARAMETERS` are two further channels that
/// carry settings in the environment with no file behind them. The last one is
/// how `git -c` reaches a subprocess, so an outer `git` leaks its overrides to
/// every `git` the test spawns unless it is cleared here.
pub fn isolated_git() -> EnvGuard {
    const GLOBAL: &str = "GIT_CONFIG_GLOBAL";
    const NOSYSTEM: &str = "GIT_CONFIG_NOSYSTEM";

    let guard = EnvGuard::new(&[
        GLOBAL,
        NOSYSTEM,
        "GIT_CONFIG_SYSTEM",
        "GIT_CONFIG_COUNT",
        "GIT_CONFIG_PARAMETERS",
    ]);
    guard.set(GLOBAL, isolated_git_config());
    guard.set(NOSYSTEM, "1");
    guard
}

/// The shared environment lock, held until this value drops.
pub struct EnvLock {
    _inner: MutexGuard<'static, ()>,
}

impl Drop for EnvLock {
    fn drop(&mut self) {
        release();
    }
}

/// Serializes environment-mutating tests and restores what it touched.
///
/// Hold it for the whole test: dropping it releases the lock and restores every
/// declared key to the value it had before.
pub struct EnvGuard {
    /// `None` when the guard nested under a lock its caller already holds, so
    /// releasing is that caller's job and not this guard's.
    owned_lock: Option<MutexGuard<'static, ()>>,
    saved: Vec<(String, Option<OsString>)>,
}

impl EnvGuard {
    /// Take the lock, record `keys`, and clear them.
    ///
    /// Declare every key the test reads or writes. Clearing up front is what
    /// makes a test independent of the developer's own shell.
    ///
    /// If this thread already holds the lock — through [`lock`] or an outer
    /// guard — this one nests inside it rather than deadlocking. That is what
    /// a test needs when it must seed a value *before* the guard exists in
    /// order to prove the guard puts it back: seeding outside the lock is the
    /// very unsynchronized write to the process environment this module owns.
    pub fn new(keys: &[&str]) -> Self {
        // A failing assertion still runs `Drop`, so the environment is restored
        // either way. Recover from poisoning so one test's failure does not
        // cascade into every later environment test.
        let lock = acquire_nested();
        let saved: Vec<_> = keys
            .iter()
            .map(|key| ((*key).to_string(), std::env::var_os(key)))
            .collect();
        for key in keys {
            std::env::remove_var(key);
        }
        Self {
            owned_lock: lock,
            saved,
        }
    }

    /// Set a declared key for this guard's lifetime.
    pub fn set(&self, key: &str, value: impl AsRef<OsStr>) {
        self.assert_declared(key);
        std::env::set_var(key, value);
    }

    /// Clear a declared key for this guard's lifetime.
    ///
    /// [`EnvGuard::new`] already clears everything it is given; this is for a
    /// test that sets a key and then needs it absent again partway through.
    pub fn remove(&self, key: &str) {
        self.assert_declared(key);
        std::env::remove_var(key);
    }

    fn assert_declared(&self, key: &str) {
        assert!(
            self.saved.iter().any(|(declared, _)| *declared == key),
            "{key} was not declared to EnvGuard::new, so it cannot be restored"
        );
    }
}

impl Drop for EnvGuard {
    fn drop(&mut self) {
        // Only the guard that took the lock clears the thread's ownership flag.
        // The restore below still runs under the mutex either way: this guard's
        // own `MutexGuard` field drops after this body, and a nested guard is
        // covered by the outer holder.
        if self.owned_lock.is_some() {
            release();
        }
        for (key, value) in &self.saved {
            match value {
                Some(value) => std::env::set_var(key, value),
                None => std::env::remove_var(key),
            }
        }
    }
}

/// Take the shared environment lock without declaring any keys.
///
/// For a test that already saves and restores by hand. It has to be the *same*
/// lock [`EnvGuard`] takes, or the two kinds of test do not exclude each other
/// and the lock protects nothing. Prefer [`EnvGuard`] in new tests — it cannot
/// forget to restore.
pub fn lock() -> EnvLock {
    EnvLock {
        _inner: acquire_exclusive(),
    }
}

/// The environment a permission-policy test needs.
///
/// Turns product test mode on, clears the Node-side test sentinels that would
/// otherwise make the product think it is running under `vitest`, and redirects
/// both policy documents into the test's own directory so a test can never read
/// or write the developer's real policy. Three crates had spelled this same
/// five-key setup out by hand.
pub fn permission_policy(
    user_policy: &std::path::Path,
    workspace_trust: &std::path::Path,
) -> EnvGuard {
    const TESTING: &str = "BURIN_TESTING";
    const USER_POLICY: &str = "BURIN_PERMISSION_POLICY_USER_PATH";
    const WORKSPACE_TRUST: &str = "BURIN_WORKSPACE_TRUST_PATH";

    let guard = EnvGuard::new(&[TESTING, "VITEST", "NODE_ENV", USER_POLICY, WORKSPACE_TRUST]);
    guard.set(TESTING, "1");
    guard.set(USER_POLICY, user_policy);
    guard.set(WORKSPACE_TRUST, workspace_trust);
    guard
}

/// The environment a first-run / setup-guide test needs.
///
/// The first-run path resolves the provider catalog, the TUI config directory,
/// and the credential store from the environment, so a test that leaves any of
/// them ambient reads the developer's real ones. It also clears the model
/// selectors and the provider key whose absence is the whole point of a
/// first-launch fixture.
///
/// The reason this is a helper and not three `set_var` calls next to an
/// [`EnvGuard`]: a raw `std::env::set_var` inside a guarded test is restored
/// only because someone remembered to list the same key in the guard, and
/// nothing checks that they agree. Going through [`EnvGuard::set`] makes the
/// declaration load-bearing -- an undeclared key panics rather than leaking
/// past the end of the test.
pub fn first_run(
    provider_catalog: &std::path::Path,
    config_dir: &std::path::Path,
    credential_store: &std::path::Path,
) -> EnvGuard {
    const CATALOG: &str = "BURIN_PROVIDER_CATALOG_PATH";
    const CONFIG_DIR: &str = "BURIN_TUI_CONFIG_DIR";
    const CREDENTIALS: &str = "BURIN_CREDENTIAL_STORE_PATH";

    let guard = EnvGuard::new(&[
        CATALOG,
        CONFIG_DIR,
        CREDENTIALS,
        "BURIN_SKIP_KEYCHAIN",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
        "OPENROUTER_API_KEY",
    ]);
    guard.set(CATALOG, provider_catalog);
    guard.set(CONFIG_DIR, config_dir);
    guard.set(CREDENTIALS, credential_store);
    guard
}

/// Whether an environment variable of this name usually holds a key.
fn names_a_key(name: &str) -> bool {
    ["_KEY", "_KEY_ID", "_TOKEN", "_SECRET", "_PASSWORD"]
        .iter()
        .any(|end| name.to_ascii_uppercase().ends_with(end))
}

/// Compare the result of looking for a key. A failure says where the wrong key
/// came from and never prints it, because it could be a real one.
#[track_caller]
pub fn assert_key<F: PartialEq<E>, E>(found: F, expected: E, from: &str) {
    assert!(found == expected, "found a different key from {from}");
}

/// A `burin` started by a test, which may not find a real key.
///
/// `burin` is the product wherever it runs, so unlike the test binary it would
/// otherwise open the developer's own store and key files. It does not inherit
/// keys from the test runner's environment either: a test names the ones it
/// wants. `burin_launch_audit` in the app
/// crate fails on a test that starts it any other way.
pub fn burin_command(executable: impl AsRef<std::ffi::OsStr>) -> std::process::Command {
    let mut command = std::process::Command::new(executable);
    command
        .env("BURIN_SKIP_KEYCHAIN", "1")
        .env(crate::process_identity::TEST_KEYS_ONLY_ENV, "1")
        .env_remove("BURIN_TEST_KEYCHAIN");
    for (name, _) in std::env::vars_os() {
        if name.to_str().is_some_and(names_a_key) {
            command.env_remove(name);
        }
    }
    command
}

#[cfg(test)]
mod tests {
    use super::*;

    // A key per test. These tests set a starting value BEFORE taking the lock —
    // they have to, to prove the restore — so sharing one key between them would
    // be a race with the very mechanism under test.
    const RESTORED: &str = "BURIN_TEST_ENV_GUARD_RESTORED";
    const ABSENT: &str = "BURIN_TEST_ENV_GUARD_ABSENT";
    const DECLARED: &str = "BURIN_TEST_ENV_GUARD_DECLARED";
    const UNDECLARED: &str = "BURIN_TEST_ENV_GUARD_UNDECLARED";
    const REUSED: &str = "BURIN_TEST_ENV_GUARD_REUSED";

    #[test]
    fn first_run_sets_its_three_paths_and_restores_what_it_displaced() {
        // The point of routing the writes through the guard is that the keys
        // are declared, so they are restorable. Prove both halves: the paths
        // the caller asked for are what the process sees, and a pre-existing
        // value comes back afterwards. Set the starting value BEFORE the guard
        // exists, or this would not be testing the restore.
        //
        // Hold the lock across the seed. This key is a PRODUCTION one that
        // `setup_guide` and the ambient-pin tests also declare, so an unlocked
        // `set_var` here lands in the middle of one of their guards and is
        // wiped by that guard's restore, failing this test for a reason that is
        // not its subject. `first_run` nests under this lock.
        const CATALOG: &str = "BURIN_PROVIDER_CATALOG_PATH";
        let outer = lock();
        std::env::set_var(CATALOG, "/not/a/real/catalog.json");
        let catalog = std::path::Path::new("/tmp/burin-test-first-run/catalog.json");
        let config = std::path::Path::new("/tmp/burin-test-first-run/config");
        let credentials = std::path::Path::new("/tmp/burin-test-first-run/credentials.json");
        {
            let guard = first_run(catalog, config, credentials);
            assert_eq!(
                std::env::var_os(CATALOG).as_deref(),
                Some(catalog.as_os_str())
            );
            assert_eq!(
                std::env::var_os("BURIN_TUI_CONFIG_DIR").as_deref(),
                Some(config.as_os_str())
            );
            assert_eq!(
                std::env::var_os("BURIN_CREDENTIAL_STORE_PATH").as_deref(),
                Some(credentials.as_os_str())
            );
            // A first-launch fixture is about the ABSENCE of a provider key.
            // If the developer's own key leaked in, the test would measure a
            // configured machine and pass for the wrong reason.
            assert!(std::env::var_os("OPENROUTER_API_KEY").is_none());
            drop(guard);
        }
        assert_eq!(
            std::env::var(CATALOG).as_deref(),
            Ok("/not/a/real/catalog.json")
        );
        std::env::remove_var(CATALOG);
        drop(outer);
    }

    #[test]
    fn a_declared_key_is_cleared_then_restored() {
        std::env::set_var(RESTORED, "original");
        {
            let guard = EnvGuard::new(&[RESTORED]);
            assert_eq!(
                std::env::var_os(RESTORED),
                None,
                "a declared key starts cleared"
            );
            guard.set(RESTORED, "changed");
            assert_eq!(std::env::var(RESTORED).unwrap(), "changed");
        }
        assert_eq!(std::env::var(RESTORED).unwrap(), "original");
        std::env::remove_var(RESTORED);
    }

    #[test]
    fn a_key_absent_before_stays_absent_after() {
        {
            let guard = EnvGuard::new(&[ABSENT]);
            guard.set(ABSENT, "temporary");
        }
        assert_eq!(std::env::var_os(ABSENT), None);
    }

    #[test]
    #[should_panic(expected = "was not declared")]
    fn setting_an_undeclared_key_panics() {
        let guard = EnvGuard::new(&[DECLARED]);
        guard.set(UNDECLARED, "value");
    }

    /// Taking the raw lock twice on one thread used to hang forever, which
    /// reads as "still running" and burns the whole CI timeout with no clue
    /// why.
    #[test]
    #[should_panic(expected = "already holds the environment lock")]
    fn taking_the_raw_lock_twice_on_one_thread_panics_rather_than_hanging() {
        let _outer = lock();
        let _inner = lock();
    }

    /// The other half of that contract: a guard built inside a held lock is the
    /// supported way to seed a value the guard must restore, so it nests rather
    /// than deadlocking, and it leaves the outer lock held when it drops.
    #[test]
    fn a_guard_nests_under_a_lock_this_thread_already_holds() {
        let outer = lock();
        std::env::set_var(REUSED, "seeded");
        {
            let guard = EnvGuard::new(&[REUSED]);
            assert_eq!(
                std::env::var_os(REUSED),
                None,
                "a nested guard still clears what it declared"
            );
            guard.set(REUSED, "changed");
        }
        assert_eq!(
            std::env::var(REUSED).unwrap(),
            "seeded",
            "a nested guard still restores what it displaced"
        );
        std::env::remove_var(REUSED);
        // The outer lock survived the nested guard's drop, so taking it again
        // here would still panic rather than silently double-locking.
        drop(outer);
        drop(lock());
    }

    #[test]
    fn the_lock_is_reusable_once_released() {
        drop(lock());
        drop(lock());
        drop(EnvGuard::new(&[REUSED]));
        drop(lock());
    }
}
