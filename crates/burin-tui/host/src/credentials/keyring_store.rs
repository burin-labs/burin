//! The keyring-backed durable credential store: Secret Service on Linux, the
//! Credential Manager on Windows.
//!
//! Split out of the parent module because it is a self-contained backend with a
//! three-method interface ([`KeyringBackend`]) and one entry point
//! ([`durable_store_from_keyring_probe`]); the parent owns store selection,
//! access policy, and the file store it supersedes.

use std::io::{self};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use crate::private_file_transaction::FileTransaction;

use super::{read_file_store, run_with_timeout, set_owner_only_dir, CredentialStore};

/// The one operation on a platform keyring this store needs.
///
/// A trait rather than a direct `keyring::Entry` call so the Linux and Windows
/// behavior — selection, migration, and the negative control that the fallback
/// file is never written while a keyring is active — is exercised by a mock on
/// every host, including the macOS machines this is developed on. A store that
/// could only be tested on the platform it ships to would be a store nobody
/// tests.
pub(crate) trait KeyringBackend: Send + Sync {
    fn get(&self, account: &str) -> io::Result<Option<String>>;
    fn set(&self, account: &str, value: &str) -> io::Result<()>;
    fn delete(&self, account: &str) -> io::Result<()>;
}

/// Upper bound on a single platform keyring call.
///
/// A reachable keyring is not the same as a usable one. A Linux Secret Service
/// whose collection is **locked** answers `Entry::store_status()` and reads
/// immediately, then blocks the first *write* indefinitely while it waits on an
/// unlock prompt. On a headless box nothing ever answers that prompt, and the
/// call sits below the async agent loop, so no turn deadline can cancel it. The
/// first write Burin makes is the legacy-file migration inside
/// `ProviderCredentialStore::new()`, which runs at startup: unbounded, that is a
/// product that never finishes launching.
///
/// Ten seconds because an unlocked collection answers in milliseconds, so a
/// longer wait means a prompt, not slow hardware. Attended macOS Keychain
/// approval keeps its own, much longer
/// [`AGENT_CREDENTIAL_LOOKUP_TIMEOUT`](super::AGENT_CREDENTIAL_LOOKUP_TIMEOUT);
/// this bound is not on that path.
pub(crate) const KEYRING_OPERATION_TIMEOUT: Duration = Duration::from_secs(10);

/// Bounds every call to an inner backend.
///
/// The bound lives here, at the one seam every keyring call crosses, rather
/// than at each caller: [`durable_store_from_keyring_probe`] is the only way to
/// build a [`KeyringStore`], and it wraps unconditionally, so there is no
/// unbounded path left to forget.
///
/// A timeout detaches its worker thread — the platform keyring APIs offer no
/// cancellation. That is safe because the worker only writes to the keyring:
/// the index update and the legacy-file removal happen on the calling thread
/// and only after a write reported success, so a detached worker that
/// eventually lands leaves an unused copy in the keyring and never removes a
/// file out from under a caller that has already fallen back to it. The next
/// startup migrates the same values again and finishes the job.
struct TimeoutKeyring {
    inner: Arc<dyn KeyringBackend>,
    timeout: Duration,
}

impl TimeoutKeyring {
    fn wrap(inner: Arc<dyn KeyringBackend>, timeout: Duration) -> Arc<dyn KeyringBackend> {
        Arc::new(Self { inner, timeout })
    }

    fn bounded<T: Send + 'static>(
        &self,
        operation: impl FnOnce(Arc<dyn KeyringBackend>) -> io::Result<T> + Send + 'static,
    ) -> io::Result<T> {
        let inner = Arc::clone(&self.inner);
        run_with_timeout(self.timeout, move || operation(inner))
    }
}

impl KeyringBackend for TimeoutKeyring {
    fn get(&self, account: &str) -> io::Result<Option<String>> {
        let account = account.to_string();
        self.bounded(move |inner| inner.get(&account))
    }

    fn set(&self, account: &str, value: &str) -> io::Result<()> {
        let account = account.to_string();
        let value = value.to_string();
        self.bounded(move |inner| inner.set(&account, &value))
    }

    fn delete(&self, account: &str) -> io::Result<()> {
        let account = account.to_string();
        self.bounded(move |inner| inner.delete(&account))
    }
}

/// A keyring-backed durable store.
///
/// The keyring holds the secret bytes. The account **names** live in a separate
/// non-secret index file because neither the Secret Service nor the Windows
/// Credential Manager exposes a portable enumeration API through this crate's
/// interface, and `/keys` has to be able to say which providers are configured
/// without asking the user to guess names.
#[derive(Clone)]
pub(crate) struct KeyringStore {
    keyring: Arc<dyn KeyringBackend>,
    index: PathBuf,
}

/// The macOS build resolves to `Keychain` and never constructs this, but the
/// variant and its impl stay compiled and unit-tested on every host so the
/// Linux/Windows path cannot rot unobserved between Linux CI runs.
#[cfg_attr(target_os = "macos", allow(dead_code))]
impl KeyringStore {
    pub(crate) fn new(keyring: Arc<dyn KeyringBackend>, index: PathBuf) -> Self {
        Self { keyring, index }
    }

    /// Where the non-secret account index lives. The parent module uses its
    /// directory as the stable per-user location for the store's advisory lock,
    /// and names it in `Debug` output.
    pub(crate) fn index_path(&self) -> &Path {
        &self.index
    }

    pub(crate) fn list(&self) -> io::Result<Vec<String>> {
        FileTransaction::private(&self.index)
            .with_lock(|| read_account_index(&self.index), std::convert::identity)
            .map(|accounts| accounts.into_iter().collect())
    }

    pub(crate) fn get(&self, account: &str) -> io::Result<Option<String>> {
        // Read the keyring, not the index: a credential written by another
        // Burin surface (or restored from a backup) must still resolve even if
        // this machine's index has not caught up.
        self.keyring.get(account)
    }

    pub(crate) fn set(&self, account: &str, value: &str) -> io::Result<()> {
        // Secret first. If the index write then fails the credential is stored
        // but unlisted, which degrades a listing; the reverse order would
        // advertise a credential that does not exist.
        self.keyring.set(account, value)?;
        self.update_index(|accounts| {
            accounts.insert(account.to_string());
        })
    }

    pub(crate) fn delete(&self, account: &str) -> io::Result<()> {
        self.keyring.delete(account)?;
        self.update_index(|accounts| {
            accounts.remove(account);
        })
    }

    fn update_index(
        &self,
        edit: impl FnOnce(&mut std::collections::BTreeSet<String>),
    ) -> io::Result<()> {
        FileTransaction::private(&self.index).with_lock(
            || {
                let mut accounts = read_account_index(&self.index)?;
                edit(&mut accounts);
                write_account_index(&self.index, &accounts)
            },
            std::convert::identity,
        )
    }

    /// Move every secret still in the legacy file store into the keyring and
    /// delete the file.
    ///
    /// Idempotent: a missing file is a no-op, so this runs on every resolution
    /// without needing a "migrated" marker that could go stale. Fail-closed:
    /// nothing is removed unless every keyring write returned success, so a
    /// user cannot lose a credential to a half-finished move. Returns the
    /// number of secrets moved; it never returns, logs, or prints a value.
    ///
    /// Every keyring call below is already bounded, because the only
    /// constructor that reaches here wraps the backend in [`TimeoutKeyring`].
    /// That matters most on this path: it runs inside every
    /// `ProviderCredentialStore::new()`, including application startup.
    fn migrate_file_store(&self, file: &Path) -> io::Result<usize> {
        if !file.exists() {
            return Ok(0);
        }
        FileTransaction::private(file).with_lock(
            || {
                // Re-checked inside the lock: a peer process may have finished
                // the same migration between the probe above and this point.
                if !file.exists() {
                    return Ok(0);
                }
                let values = read_file_store(file)?;
                for (account, value) in &values {
                    self.keyring.set(account, value)?;
                }
                if !values.is_empty() {
                    self.update_index(|accounts| {
                        accounts.extend(values.keys().cloned());
                    })?;
                }
                // Every secret is now in the keyring, so the whole file goes:
                // it held nothing else. Truncating in place would leave the old
                // bytes recoverable in the same inode.
                remove_file_if_present(file)?;
                Ok(values.len())
            },
            std::convert::identity,
        )
    }
}

/// Remove `path`, treating "already gone" as success — a peer process may have
/// finished the same migration first.
fn remove_file_if_present(path: &Path) -> io::Result<()> {
    match std::fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error),
    }
}

/// Pick the durable backend from an explicit keyring probe, migrating any
/// legacy file-stored secrets into the keyring when one is reachable.
///
/// Taking the probe as an argument is what makes both directions assertable on
/// one host: the ambient answer on a developer's macOS machine can only ever
/// exercise one of them.
///
/// This is also where the keyring gets its time bound. Wrapping here rather
/// than at the probe means a *reachable but locked* keyring — one that passes
/// `store_status` and then blocks forever on the first write — degrades to the
/// file store with a stated reason instead of hanging startup.
#[cfg_attr(target_os = "macos", allow(dead_code))]
pub(crate) fn durable_store_from_keyring_probe(
    probe: Result<Arc<dyn KeyringBackend>, String>,
    file: PathBuf,
    index: PathBuf,
) -> (CredentialStore, Option<String>) {
    durable_store_from_keyring_probe_with(probe, file, index, KEYRING_OPERATION_TIMEOUT)
}

/// The decision itself, with the bound supplied, so a test can prove the locked
/// direction in milliseconds instead of waiting out the production timeout.
#[cfg_attr(target_os = "macos", allow(dead_code))]
pub(crate) fn durable_store_from_keyring_probe_with(
    probe: Result<Arc<dyn KeyringBackend>, String>,
    file: PathBuf,
    index: PathBuf,
    timeout: Duration,
) -> (CredentialStore, Option<String>) {
    let keyring = match probe {
        Ok(keyring) => keyring,
        Err(reason) => return (CredentialStore::File(file), Some(reason)),
    };
    let store = KeyringStore::new(TimeoutKeyring::wrap(keyring, timeout), index);
    match store.migrate_file_store(&file) {
        Ok(_) => (CredentialStore::Keyring(store), None),
        // The move failed, so the secrets are still in the file. Keep reading
        // them from there and say so, rather than presenting an empty keyring
        // as if the user had never configured a key.
        Err(error) => (
            CredentialStore::File(file),
            Some(format!("keyring migration failed: {error}")),
        ),
    }
}

/// The operating system keyring: Secret Service on Linux, Credential Manager on
/// Windows, both via `keyring`'s platform stores.
struct SystemKeyring;

impl KeyringBackend for SystemKeyring {
    fn get(&self, account: &str) -> io::Result<Option<String>> {
        let entry = system_keyring_entry(account)?;
        match entry.get_secret() {
            Ok(bytes) => String::from_utf8(bytes)
                .map(Some)
                .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error)),
            Err(keyring::Error::NoEntry) => Ok(None),
            Err(error) => Err(io::Error::other(format!("keyring get: {error}"))),
        }
    }

    fn set(&self, account: &str, value: &str) -> io::Result<()> {
        system_keyring_entry(account)?
            .set_secret(value.as_bytes())
            .map_err(|error| io::Error::other(format!("keyring set: {error}")))
    }

    fn delete(&self, account: &str) -> io::Result<()> {
        match system_keyring_entry(account)?.delete_credential() {
            Ok(()) | Err(keyring::Error::NoEntry) => Ok(()),
            Err(error) => Err(io::Error::other(format!("keyring delete: {error}"))),
        }
    }
}

/// Same `com.burin` service name Swift's `CredentialService` and the macOS
/// Keychain path use, so one account name means one credential on every
/// platform.
const KEYRING_SERVICE: &str = "com.burin";

fn system_keyring_entry(account: &str) -> io::Result<keyring::Entry> {
    keyring::Entry::new(KEYRING_SERVICE, account)
        .map_err(|error| io::Error::other(format!("create keyring entry: {error}")))
}

/// Probe the platform keyring once, before anything is stored in it.
///
/// `keyring::Entry::store_status()` performs (and caches) the platform store
/// initialization, which on Linux is the D-Bus connection to the Secret
/// Service. A headless server with no session bus, a locked collection, or a
/// container without a secret daemon all fail here — and that error string is
/// exactly the non-secret reason a user needs to see next to "file fallback".
#[cfg_attr(target_os = "macos", allow(dead_code))]
pub(crate) fn system_keyring() -> Result<Arc<dyn KeyringBackend>, String> {
    match keyring::Entry::store_status() {
        Ok(()) => Ok(Arc::new(SystemKeyring)),
        Err(error) => Err(format!("no system keyring available: {error}")),
    }
}

fn read_account_index(path: &Path) -> io::Result<std::collections::BTreeSet<String>> {
    if !path.exists() {
        return Ok(std::collections::BTreeSet::new());
    }
    let text = burin_tui_durable_file::read_to_string(path)?;
    if text.trim().is_empty() {
        return Ok(std::collections::BTreeSet::new());
    }
    serde_json::from_str::<std::collections::BTreeSet<String>>(&text).map_err(|error| {
        io::Error::new(
            io::ErrorKind::InvalidData,
            format!("credential account index is invalid: {error}"),
        )
    })
}

fn write_account_index(
    path: &Path,
    accounts: &std::collections::BTreeSet<String>,
) -> io::Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
        set_owner_only_dir(parent)?;
    }
    let data = serde_json::to_vec_pretty(accounts)
        .map_err(|err| io::Error::other(format!("encode credential account index: {err}")))?;
    // Owner-only like the credential file it replaces: the index carries no
    // secret, but it does say which providers this user has configured.
    burin_tui_util::private_state::write_private_atomic(path, &data)
}
