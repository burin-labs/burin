//! Credential storage for the Rust TUI host boundary.
//!
//! The Harn `credentials.*` wrappers expect the same durable store that Swift's
//! `CredentialService` uses: `com.burin` generic-password entries in the
//! operating system's credential store. macOS uses the login Keychain through
//! `security-framework`; Linux uses the Secret Service over D-Bus and Windows
//! uses the Credential Manager, both through the `keyring` crate this crate
//! already links for MCP client secrets.
//!
//! A 0600 JSON dictionary at the cross-platform config path is the **fallback**,
//! not the default: it is used only where no keyring is reachable (a headless
//! Linux server with no Secret Service on the bus, a container, CI). That
//! degrade is reported, never silent — [`ProviderCredentialStore::backend`]
//! names the active backend and [`ProviderCredentialStore::fallback_reason`]
//! carries the non-secret reason the keyring was not used.
//!
//! A deployment that has no keyring but does hold its own secrets can seal the
//! fallback: with `BURIN_CREDENTIAL_FILE_KEY` (or `_KEY_FILE`) set, the file
//! store is the encrypted document in [`encrypted_file`] rather than plaintext,
//! and the backend says so.
//!
//! This module keeps that storage local to the thin host adapter so Harn
//! pipelines can stay data-driven.

use std::collections::{BTreeMap, BTreeSet};
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use burin_tui_util::test_only_override::test_only_overrides_allowed;

use crate::private_file_transaction::FileTransaction;

/// The memoized account listing, or the memoized reason it could not be read.
type AccountListingCache = Arc<Mutex<Option<Result<Arc<BTreeSet<String>>, Arc<String>>>>>;
static CREDENTIAL_WRITES: AtomicU64 = AtomicU64::new(0);

/// Whether this process may reach the operating system's credential store.
mod access_policy;
mod credential_files;
mod harn_secret_path;
pub use credential_files::credential_file_paths;
pub use harn_secret_path::{harn_secret_store_access, HarnSecretStoreAccess};
/// The file fallback sealed with a user-held key.
pub mod encrypted_file;
/// The Linux/Windows keyring backend. Named `keyring_store` so it cannot
/// shadow the `keyring` crate it is built on.
mod keyring_store;

use encrypted_file::{EncryptedFileStore, FileKey};

use access_policy::{system_credential_access, CREDENTIAL_STORE_PATH_ENV};
// Re-exported at the parent's path: sibling modules ask the credential store —
// not a separate policy module — whether they may reach the operating system's
// credential store, so the store stays the single seam they know about.
#[cfg(test)]
pub(crate) use access_policy::system_credential_access_for;
pub(crate) use access_policy::{
    credential_store_override_for, keychain_disabled, SystemCredentialAccess,
};
pub use burin_tui_util::process_identity::declare_burin_process;

use keyring_store::KeyringStore;
#[cfg(not(target_os = "macos"))]
use keyring_store::{durable_store_from_keyring_probe, system_keyring};

/// Upper bound for a credential lookup made on an agent's tool-call path.
///
/// macOS can wait for a Keychain approval dialog indefinitely. That wait sits
/// below the async agent loop, so its normal turn deadline cannot cancel it.
/// Keep the bound long enough for an attended approval while guaranteeing that
/// headless and remote callers get a typed timeout instead of a stuck run.
pub const AGENT_CREDENTIAL_LOOKUP_TIMEOUT: Duration = Duration::from_secs(60);
/// Which durable backend a [`ProviderCredentialStore`] actually resolved to.
///
/// Typed rather than prose because "we fell back to a plain file" is a fact a
/// user is entitled to see: it is the difference between a secret the operating
/// system encrypts and one that is merely owner-readable. Diagnostics such as
/// `burin headless keys list` print it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CredentialBackend {
    /// No durable storage at all: `BURIN_SKIP_KEYCHAIN`, or a test process
    /// without the `BURIN_TEST_KEYCHAIN` opt-in. Reads return nothing and
    /// writes are dropped.
    Disabled,
    /// The macOS login Keychain, `com.burin` generic passwords.
    MacosKeychain,
    /// The operating system's keyring: Secret Service (D-Bus) on Linux,
    /// Credential Manager on Windows.
    SystemKeyring,
    /// An owner-only JSON file. Either an explicitly supplied hermetic store,
    /// or the fallback where no keyring is reachable.
    File,
    /// The same fallback, sealed with the key `BURIN_CREDENTIAL_FILE_KEY`
    /// supplies. File permissions still apply; the bytes are also encrypted.
    EncryptedFile,
}

impl CredentialBackend {
    /// Stable identifier for JSON output and logs.
    pub fn id(self) -> &'static str {
        match self {
            Self::Disabled => "disabled",
            Self::MacosKeychain => "macos-keychain",
            Self::SystemKeyring => "system-keyring",
            Self::File => "file",
            Self::EncryptedFile => "encrypted-file",
        }
    }

    /// Whether the operating system, rather than file permissions alone,
    /// protects the stored bytes.
    pub fn is_os_protected(self) -> bool {
        matches!(self, Self::MacosKeychain | Self::SystemKeyring)
    }

    /// Whether the stored bytes are unreadable without a key, whoever holds
    /// it: the operating system or the user. `File` is the one backend where
    /// possession of the file is possession of the secrets.
    pub fn is_encrypted_at_rest(self) -> bool {
        matches!(
            self,
            Self::MacosKeychain | Self::SystemKeyring | Self::EncryptedFile
        )
    }

    /// One plain-language line for a diagnostics surface.
    pub fn description(self) -> &'static str {
        match self {
            Self::Disabled => "durable credential storage is switched off for this process",
            Self::MacosKeychain => "macOS login Keychain",
            Self::SystemKeyring => {
                if cfg!(windows) {
                    "Windows Credential Manager"
                } else {
                    "system keyring (Secret Service)"
                }
            }
            Self::File => "file readable only by your user account (no keyring available)",
            Self::EncryptedFile => {
                "file sealed with your BURIN_CREDENTIAL_FILE_KEY (no keyring available)"
            }
        }
    }
}

/// The one rendering of a `/keys list` answer, shared by the TUI slash command
/// and `burin headless keys list`.
///
/// It lives here, beside [`CredentialBackend`], because "where are my keys
/// stored" is a fact about the store, and two surfaces rendering it separately
/// is how one of them ends up silently omitting a file fallback.
pub fn render_credential_listing(
    backend: CredentialBackend,
    fallback_reason: Option<&str>,
    accounts: &[String],
) -> String {
    let mut text = format!("Storage: {}", backend.description());
    if let Some(reason) = fallback_reason {
        text.push_str(&format!("\n  Reason: {reason}"));
    }
    text.push('\n');
    if accounts.is_empty() {
        text.push_str("No credentials stored.");
    } else {
        text.push_str(
            &accounts
                .iter()
                .map(|account| format!("  {account}: set"))
                .collect::<Vec<_>>()
                .join("\n"),
        );
    }
    text
}

#[derive(Clone)]
pub(crate) enum CredentialStore {
    Disabled,
    File(PathBuf),
    EncryptedFile(EncryptedFileStore),
    #[cfg(target_os = "macos")]
    Keychain,
    /// Deliberately **not** platform-gated. The default resolution is what
    /// differs per platform; keeping the variant itself universal is what lets
    /// the Linux/Windows behavior be exercised by a mock keyring on any host,
    /// including the macOS workstations this is written on.
    #[cfg_attr(target_os = "macos", allow(dead_code))]
    Keyring(KeyringStore),
}

impl std::fmt::Debug for CredentialStore {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Disabled => formatter.write_str("Disabled"),
            Self::File(path) => formatter.debug_tuple("File").field(path).finish(),
            Self::EncryptedFile(store) => formatter
                .debug_tuple("EncryptedFile")
                .field(&store.path())
                .finish(),
            #[cfg(target_os = "macos")]
            Self::Keychain => formatter.write_str("Keychain"),
            Self::Keyring(store) => formatter
                .debug_struct("Keyring")
                .field("account_index", &store.index_path())
                .finish(),
        }
    }
}

/// Durable provider credential store shared by host capabilities and the Rust
/// TUI `/keys` surfaces.
#[derive(Debug, Clone)]
pub struct ProviderCredentialStore {
    store: CredentialStore,
    /// Non-secret reason the operating system keyring was not used, when this
    /// store fell back to a file. `None` for every other backend.
    fallback_reason: Option<String>,
    /// The account names this store holds, memoized for the presence question.
    ///
    /// Account names are not secrets, and enumerating them is one cheap,
    /// prompt-free query where reading 38 provider items is 38 Keychain access
    /// dialogs. Callers that ask "does this provider have a key" ask this
    /// instead. Invalidated by `set` and `delete` so a store that just wrote a
    /// credential does not go on answering from a listing taken before it.
    accounts: AccountListingCache,
    accounts_generation: Arc<AtomicU64>,
}

impl ProviderCredentialStore {
    /// Resolve the process default store. Honors `BURIN_CREDENTIAL_STORE_PATH`
    /// for hermetic runs and `BURIN_SKIP_KEYCHAIN=1` for disabled-keychain
    /// checks.
    pub fn new() -> io::Result<Self> {
        let override_path = credential_store_override_for(
            non_empty_env(CREDENTIAL_STORE_PATH_ENV).as_deref(),
            test_only_overrides_allowed(),
        );
        Self::resolve(override_path.as_deref())
    }

    /// Build a file-backed store at a caller-supplied path. Intended for tests
    /// and hermetic tooling; production callers should use [`Self::new`].
    pub fn file(path: impl Into<PathBuf>) -> Self {
        Self::from_parts(CredentialStore::File(path.into()), None)
    }

    /// Build a sealed file store at a caller-supplied path with an explicit
    /// key. Tests and hermetic tooling; production resolves the key from the
    /// environment in [`Self::new`].
    pub fn encrypted_file(path: impl Into<PathBuf>, key: FileKey) -> Self {
        Self::from_parts(
            CredentialStore::EncryptedFile(EncryptedFileStore::new(path.into(), key)),
            None,
        )
    }

    fn from_parts(store: CredentialStore, fallback_reason: Option<String>) -> Self {
        Self {
            store,
            fallback_reason,
            accounts: Arc::default(),
            accounts_generation: Arc::new(AtomicU64::new(
                CREDENTIAL_WRITES.load(Ordering::Acquire),
            )),
        }
    }

    pub(crate) fn resolve(file_override: Option<&Path>) -> io::Result<Self> {
        let (store, fallback_reason) = CredentialStore::resolve(file_override)?;
        Ok(Self::from_parts(store, fallback_reason))
    }

    /// Which durable backend this store actually uses.
    ///
    /// The point of the typed answer is that a file fallback is a visible fact.
    /// Diagnostics print it beside [`Self::fallback_reason`] so a user on a
    /// headless Linux box learns their keys are in a plain file rather than
    /// assuming the keyring took them.
    pub fn backend(&self) -> CredentialBackend {
        match &self.store {
            CredentialStore::Disabled => CredentialBackend::Disabled,
            CredentialStore::File(_) => CredentialBackend::File,
            CredentialStore::EncryptedFile(_) => CredentialBackend::EncryptedFile,
            #[cfg(target_os = "macos")]
            CredentialStore::Keychain => CredentialBackend::MacosKeychain,
            CredentialStore::Keyring(_) => CredentialBackend::SystemKeyring,
        }
    }

    /// Why the operating system keyring was not used, when this store fell back
    /// to a file. Non-secret and safe to print: it is the keyring
    /// initialization error, never a credential value.
    pub fn fallback_reason(&self) -> Option<&str> {
        self.fallback_reason.as_deref()
    }

    /// Whether this store is inert: it will neither read nor write any durable
    /// credential.
    ///
    /// Public so an integration-test binary — which links this crate compiled
    /// without `cfg(test)`, the shape the unit-test terms cannot see — can
    /// assert the same decision the product path takes.
    pub fn is_disabled(&self) -> bool {
        matches!(self.store, CredentialStore::Disabled)
    }

    pub fn list(&self) -> io::Result<Vec<String>> {
        self.store.list()
    }

    pub fn get(&self, account: &str) -> io::Result<Option<String>> {
        self.store.get(account)
    }

    /// Read a credential without allowing an OS credential prompt to stall an
    /// agent run forever. The worker is detached on timeout because platform
    /// keychain APIs do not provide cancellation.
    pub fn get_with_timeout(&self, account: &str, timeout: Duration) -> io::Result<Option<String>> {
        let store = self.store.clone();
        let account = account.to_string();
        run_with_timeout(timeout, move || store.get(&account))
    }

    /// Store `account`'s credential.
    ///
    /// A blank value is refused rather than written. Presence on an OS-backed
    /// store is answered from account names alone — the value cannot be
    /// inspected without raising a Keychain dialog — so "this account is
    /// listed" only means "this account has a credential" if a blank can never
    /// be written in the first place. This is the guard that makes it true.
    pub fn set(&self, account: &str, value: &str) -> io::Result<()> {
        if value.trim().is_empty() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "a blank credential is not a credential; delete the account instead",
            ));
        }
        let result = self.store.set(account, value);
        self.forget_account_listing();
        result
    }

    /// Whether `account` is held durably, answered from the store's account
    /// listing rather than by reading the credential.
    ///
    /// On macOS the difference is the whole point: enumerating `com.burin`
    /// generic-password *attributes* raises no Keychain access dialog, while
    /// reading one item's *data* raises one per item this binary is not yet
    /// trusted for. The picker asks this for all 38 auth-required catalog
    /// providers each time it opens.
    ///
    /// Bounded like every other credential operation, and memoized for this
    /// store's lifetime so the picker's sweep is a single listing.
    pub fn has_credential(&self, account: &str) -> io::Result<bool> {
        Ok(self.account_listing()?.contains(account))
    }

    /// Presence in a running session also observes writes through other store
    /// instances, such as `/keys`, without repeating a failed listing for each
    /// provider in a status sweep.
    pub fn has_current_credential(&self, account: &str) -> io::Result<bool> {
        let generation = CREDENTIAL_WRITES.load(Ordering::Acquire);
        if self.accounts_generation.load(Ordering::Acquire) != generation {
            let mut accounts = self
                .accounts
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if self.accounts_generation.load(Ordering::Acquire) != generation {
                *accounts = None;
                self.accounts_generation
                    .store(generation, Ordering::Release);
            }
        }
        self.has_credential(account)
    }

    /// The accounts this store holds, memoized — **including a failure**.
    ///
    /// Caching the failure is the point, not an optimization. The picker asks
    /// `has_credential` once per auth-required catalog provider, 38 of them; if
    /// an unreadable or wedged store were retried per question, one picker open
    /// would serve 38 consecutive lookup timeouts instead of one. A store that
    /// could not be listed cannot be listed again a microsecond later, so the
    /// first answer stands for this store's lifetime and every caller sees the
    /// same failure at once.
    fn account_listing(&self) -> io::Result<Arc<BTreeSet<String>>> {
        // The lock is held across the listing so concurrent askers wait for one
        // store read instead of racing into several.
        let mut cached = self
            .accounts
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if let Some(accounts) = cached.as_ref() {
            return accounts
                .clone()
                .map_err(|message| io::Error::other(message.to_string()));
        }
        let store = self.store.clone();
        let outcome = run_with_timeout(AGENT_CREDENTIAL_LOOKUP_TIMEOUT, move || {
            store.present_accounts()
        })
        .map(|accounts| Arc::new(accounts.into_iter().collect::<BTreeSet<_>>()))
        .map_err(|error| Arc::new(error.to_string()));
        *cached = Some(outcome.clone());
        outcome.map_err(|message| io::Error::other(message.to_string()))
    }

    fn forget_account_listing(&self) {
        // `/keys` and a running engine use separate instances of the same
        // backend. One write invalidates their prompt-free presence answers.
        CREDENTIAL_WRITES.fetch_add(1, Ordering::Release);
        *self
            .accounts
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = None;
    }

    /// The default store, opened as the durable hop of the credential
    /// precedence order, or `None` when it cannot be opened.
    ///
    /// Callers that resolve a credential pass this so model preflight and the
    /// `credentials.get` op share one owner for that order instead of each
    /// deciding where to look. A `None` here is not an error: the order simply
    /// stops after the environment and dotenv steps.
    pub fn default_durable_source() -> Option<Self> {
        Self::new().ok()
    }

    pub fn delete(&self, account: &str) -> io::Result<()> {
        let result = self.store.delete(account);
        self.forget_account_listing();
        result
    }

    /// Refresh `account`'s credential under a **cross-process exclusive lock**,
    /// so multiple Burin IDE instances sharing this store never present the same
    /// rotating OAuth refresh token to the provider at once (one would win, the
    /// others would get `invalid_grant` and break the connection).
    ///
    /// The lock is taken on a sidecar lock file; once held, the credential is
    /// **re-read and re-checked** with `is_stale` — a peer instance may have
    /// refreshed while we were blocked, in which case its fresh value is
    /// returned and `refresh` is never called. Otherwise `refresh` runs, its
    /// result is persisted, and returned.
    pub fn refresh_single_flight<F>(
        &self,
        account: &str,
        is_stale: impl Fn(&str) -> bool,
        refresh: F,
    ) -> io::Result<String>
    where
        F: FnOnce() -> io::Result<String>,
    {
        // Held for the duration of the critical section; dropping it releases
        // the OS lock.
        let _lock = self.acquire_refresh_lock(account)?;
        if let Some(current) = self.get(account)? {
            if !is_stale(&current) {
                return Ok(current);
            }
        }
        let refreshed = refresh()?;
        self.set(account, &refreshed)?;
        Ok(refreshed)
    }

    /// Open and exclusively lock the per-account refresh lock file. Returns the
    /// locked handle; the OS lock is released when it is dropped.
    fn acquire_refresh_lock(&self, account: &str) -> io::Result<std::fs::File> {
        let path = self.refresh_lock_path(account)?;
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let file = std::fs::OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .truncate(false)
            .open(&path)?;
        // std::fs::File::lock (stable since Rust 1.89) takes an advisory
        // exclusive lock that, on Unix, serializes across separate opens — so
        // peer processes (and threads) block here until the holder drops it.
        file.lock()?;
        Ok(file)
    }

    fn refresh_lock_path(&self, account: &str) -> io::Result<PathBuf> {
        let dir = match &self.store {
            CredentialStore::File(path) => path
                .parent()
                .map(Path::to_path_buf)
                .unwrap_or_else(|| PathBuf::from(".")),
            CredentialStore::EncryptedFile(store) => store
                .path()
                .parent()
                .map(Path::to_path_buf)
                .unwrap_or_else(|| PathBuf::from(".")),
            // The Keychain store has no backing file, and the disabled store
            // none either — a stable per-user temp path is enough for the
            // cross-process advisory lock (the account name is the key).
            #[cfg(target_os = "macos")]
            CredentialStore::Keychain => std::env::temp_dir(),
            // The keyring store's account index sits beside where the file
            // store would have been, so its directory is the stable per-user
            // location for the same advisory lock.
            CredentialStore::Keyring(store) => store
                .index_path()
                .parent()
                .map(Path::to_path_buf)
                .unwrap_or_else(std::env::temp_dir),
            CredentialStore::Disabled => std::env::temp_dir(),
        };
        Ok(dir.join(format!(".burin-refresh-{}.lock", sanitize_account(account))))
    }
}

/// The store is the durable hop of the credential precedence order owned by
/// `provider_env::resolve_credential`.
impl burin_tui_util::provider_env::DurableCredentialSource for ProviderCredentialStore {
    fn credential(&self, account: &str) -> Result<Option<String>, String> {
        // Bounded: macOS can wait on a Keychain approval dialog indefinitely,
        // and this hop now also runs during model resolution at startup, so an
        // unbounded read there would stall the first turn.
        self.get_with_timeout(account, AGENT_CREDENTIAL_LOOKUP_TIMEOUT)
            .map_err(|error| error.to_string())
    }

    /// Presence without a secret read, so the picker's per-provider sweep costs
    /// one prompt-free account listing instead of one Keychain access dialog
    /// per provider.
    fn has_credential(&self, account: &str) -> Result<bool, String> {
        ProviderCredentialStore::has_credential(self, account).map_err(|error| error.to_string())
    }
}

fn run_with_timeout<T: Send + 'static>(
    timeout: Duration,
    operation: impl FnOnce() -> io::Result<T> + Send + 'static,
) -> io::Result<T> {
    let (sender, receiver) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let _ = sender.send(operation());
    });
    receiver.recv_timeout(timeout).unwrap_or_else(|_| {
        Err(io::Error::new(
            io::ErrorKind::TimedOut,
            format!(
                "credential lookup did not finish within {} seconds",
                timeout.as_secs()
            ),
        ))
    })
}

/// Render an account name safe for use in a lock file name.
fn sanitize_account(account: &str) -> String {
    account
        .chars()
        .map(|ch| if ch.is_ascii_alphanumeric() { ch } else { '_' })
        .collect()
}

impl CredentialStore {
    /// Resolve the process default store, plus the non-secret reason the
    /// operating system keyring was not used when the answer is a fallback
    /// file.
    pub(crate) fn resolve(file_override: Option<&Path>) -> io::Result<(Self, Option<String>)> {
        let access = system_credential_access();
        if access == SystemCredentialAccess::SkippedByEnvironment {
            return Ok((Self::Disabled, None));
        }
        // Read once, here, so the misconfigured-key-file error surfaces where
        // the store is opened instead of being rediscovered on every read.
        let file_key = FileKey::from_environment()?;
        Self::resolve_with_key(access, file_override, file_key)
    }

    /// The decision with its environment inputs supplied, so a test can prove
    /// the sealed direction without mutating process environment that other
    /// tests resolving a file store would see.
    pub(crate) fn resolve_with_key(
        access: SystemCredentialAccess,
        file_override: Option<&Path>,
        file_key: Option<FileKey>,
    ) -> io::Result<(Self, Option<String>)> {
        // An explicitly supplied file store reaches neither the operating
        // system's credential store nor the developer's default credentials
        // file, so the test-process term has nothing left to deny. This is the
        // ordering that keeps `BURIN_CREDENTIAL_STORE_PATH` the hermetic
        // credential fixture it already is for dozens of tests.
        if let Some(path) = file_override {
            return Ok(Self::seal_file_fallback(
                Self::File(path.to_path_buf()),
                None,
                file_key,
            ));
        }
        if access == SystemCredentialAccess::TestProcess {
            return Ok((Self::Disabled, None));
        }
        #[cfg(target_os = "macos")]
        {
            let _ = file_key;
            Ok((Self::Keychain, None))
        }
        #[cfg(not(target_os = "macos"))]
        {
            let file = default_credentials_file().ok_or_else(|| {
                io::Error::other("could not resolve credentials config directory")
            })?;
            let index = default_account_index_file().ok_or_else(|| {
                io::Error::other("could not resolve credentials config directory")
            })?;
            let (store, reason) = durable_store_from_keyring_probe(system_keyring(), file, index);
            Ok(Self::seal_file_fallback(store, reason, file_key))
        }
    }

    /// Apply the user's file key to a resolved store.
    ///
    /// Only a file store changes: a keyring outranks the key, and a disabled
    /// store stays disabled. With a key, the plaintext file's secrets move into
    /// the sealed sibling and the plaintext is removed; if that move fails the
    /// plaintext store stays in use and the reason says so, mirroring the
    /// keyring migration. Without a key, a sealed sibling that already exists
    /// is named in the reason rather than silently ignored, because its
    /// credentials are unreachable until the key comes back.
    fn seal_file_fallback(
        store: Self,
        reason: Option<String>,
        file_key: Option<FileKey>,
    ) -> (Self, Option<String>) {
        let Self::File(plaintext) = store else {
            return (store, reason);
        };
        let sealed_path = EncryptedFileStore::sibling_of(&plaintext);
        let Some(key) = file_key else {
            if sealed_path.exists() {
                return (
                    Self::File(plaintext),
                    Some(append_reason(
                        reason,
                        format!(
                            "a sealed credential file exists at {} but {} is not set, so the credentials in it are unreachable",
                            sealed_path.display(),
                            encrypted_file::FILE_KEY_ENV
                        ),
                    )),
                );
            }
            return (Self::File(plaintext), reason);
        };
        let sealed = EncryptedFileStore::new(sealed_path, key);
        match sealed.absorb_plaintext(&plaintext) {
            Ok(_) => (Self::EncryptedFile(sealed), reason),
            Err(error) => (
                Self::File(plaintext),
                Some(append_reason(
                    reason,
                    format!("sealing the credential file failed: {error}"),
                )),
            ),
        }
    }

    pub(crate) fn list(&self) -> io::Result<Vec<String>> {
        match self {
            Self::Disabled => Ok(Vec::new()),
            Self::File(path) => FileTransaction::private(path).with_lock(
                || Ok(read_file_store(path)?.keys().cloned().collect()),
                std::convert::identity,
            ),
            Self::EncryptedFile(store) => store.list(),
            #[cfg(target_os = "macos")]
            Self::Keychain => macos_keychain::list(),
            Self::Keyring(store) => store.list(),
        }
    }

    /// The accounts that hold a usable credential, for the presence question.
    ///
    /// A stored-but-blank value is not a credential — treating one as present
    /// would trade a "missing key" at config time for a provider auth failure
    /// at dispatch. The file backend already has every value in hand and
    /// filters on it exactly. The OS-backed stores cannot see a value without
    /// reading it (which is the Keychain dialog this whole path exists to
    /// avoid), so they answer from names alone; [`Self::set`] refusing to write
    /// a blank is what makes that answer sound.
    pub(crate) fn present_accounts(&self) -> io::Result<Vec<String>> {
        match self {
            Self::File(path) => FileTransaction::private(path).with_lock(
                || {
                    Ok(read_file_store(path)?
                        .into_iter()
                        .filter(|(_, value)| !value.trim().is_empty())
                        .map(|(account, _)| account)
                        .collect())
                },
                std::convert::identity,
            ),
            Self::EncryptedFile(store) => store.present_accounts(),
            _ => self.list(),
        }
    }

    pub(crate) fn get(&self, account: &str) -> io::Result<Option<String>> {
        match self {
            Self::Disabled => Ok(None),
            Self::File(path) => FileTransaction::private(path).with_lock(
                || Ok(read_file_store(path)?.get(account).cloned()),
                std::convert::identity,
            ),
            Self::EncryptedFile(store) => store.get(account),
            #[cfg(target_os = "macos")]
            Self::Keychain => macos_keychain::get(account),
            Self::Keyring(store) => store.get(account),
        }
    }

    pub(crate) fn set(&self, account: &str, value: &str) -> io::Result<()> {
        match self {
            Self::Disabled => Ok(()),
            Self::File(path) => FileTransaction::private(path).with_lock(
                || {
                    let mut values = read_file_store(path)?;
                    values.insert(account.to_string(), value.to_string());
                    write_file_store(path, &values)
                },
                std::convert::identity,
            ),
            Self::EncryptedFile(store) => store.set(account, value),
            #[cfg(target_os = "macos")]
            Self::Keychain => macos_keychain::set(account, value),
            Self::Keyring(store) => store.set(account, value),
        }
    }

    pub(crate) fn delete(&self, account: &str) -> io::Result<()> {
        match self {
            Self::Disabled => Ok(()),
            Self::File(path) => FileTransaction::private(path).with_lock(
                || {
                    let mut values = read_file_store(path)?;
                    values.remove(account);
                    write_file_store(path, &values)
                },
                std::convert::identity,
            ),
            Self::EncryptedFile(store) => store.delete(account),
            #[cfg(target_os = "macos")]
            Self::Keychain => macos_keychain::delete(account),
            Self::Keyring(store) => store.delete(account),
        }
    }
}

fn append_reason(existing: Option<String>, addition: String) -> String {
    match existing {
        Some(reason) => format!("{reason}; {addition}"),
        None => addition,
    }
}

fn read_file_store(path: &Path) -> io::Result<BTreeMap<String, String>> {
    if !path.exists() {
        return Ok(BTreeMap::new());
    }
    let mut file = burin_tui_durable_file::open(path)?;
    let mut text = String::new();
    file.read_to_string(&mut text)?;
    serde_json::from_str::<BTreeMap<String, String>>(&text).map_err(|error| {
        io::Error::new(
            io::ErrorKind::InvalidData,
            format!("credential store is invalid: {error}"),
        )
    })
}

fn write_file_store(path: &Path, values: &BTreeMap<String, String>) -> io::Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
        set_owner_only_dir(parent)?;
    }
    let data = serde_json::to_vec_pretty(values)
        .map_err(|err| io::Error::other(format!("encode credentials: {err}")))?;
    burin_tui_util::private_state::write_private_atomic(path, &data)
}

#[cfg(unix)]
fn set_owner_only_dir(path: &Path) -> io::Result<()> {
    use std::os::unix::fs::PermissionsExt;

    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700))
}

#[cfg(not(unix))]
fn set_owner_only_dir(_path: &Path) -> io::Result<()> {
    Ok(())
}

#[cfg(not(target_os = "macos"))]
fn default_credentials_file() -> Option<PathBuf> {
    default_config_dir().map(|dir| dir.join("credentials.json"))
}

/// Where the keyring backend records which accounts exist. Beside the file
/// store it supersedes, and holding names only — never a secret.
#[cfg(not(target_os = "macos"))]
fn default_account_index_file() -> Option<PathBuf> {
    default_config_dir().map(|dir| dir.join("credential-accounts.json"))
}

#[cfg(not(target_os = "macos"))]
fn default_config_dir() -> Option<PathBuf> {
    #[cfg(windows)]
    {
        if let Some(app_data) = non_empty_env("APPDATA") {
            return Some(PathBuf::from(app_data).join("Burin"));
        }
    }
    if let Some(xdg) = non_empty_env("XDG_CONFIG_HOME") {
        return Some(PathBuf::from(xdg).join("burin"));
    }
    burin_tui_util::paths::home_dir().map(|home| home.join(".config").join("burin"))
}

fn non_empty_env(name: &str) -> Option<std::ffi::OsString> {
    let value = std::env::var_os(name)?;
    if value.is_empty() {
        None
    } else {
        Some(value)
    }
}

#[cfg(target_os = "macos")]
mod macos_keychain;

#[cfg(test)]
mod tests;
