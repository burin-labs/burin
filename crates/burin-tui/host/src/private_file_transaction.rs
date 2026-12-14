//! Cross-process transaction boundary for local files.
//!
//! The coordinator contains no resource values. SQLite provides a portable,
//! crash-releasing lock shared with BurinCore's Swift projection. Permission
//! policy is explicit because project metadata must not inherit secret-store
//! ownership bits.

use std::io;
use std::path::{Path, PathBuf};
use std::time::Duration;

use rusqlite::{Connection, ErrorCode, TransactionBehavior};

const LOCK_SUFFIX: &str = ".lock.sqlite3";

/// The admission bound a contended transaction actually installed, reported as
/// the cause of the resulting error.
///
/// Callers pick very different bounds — project metadata takes a short
/// admission wait, the secret store takes a long custody wait — and mixing them
/// up is the regression worth catching. Carrying the bound on the error makes
/// that a fact a caller can read, so a test asserts which bound the write path
/// chose instead of timing how long the machine happened to take.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct AdmissionExpired {
    bound: Duration,
}

impl AdmissionExpired {
    pub(crate) fn bound(&self) -> Duration {
        self.bound
    }
}

impl std::fmt::Display for AdmissionExpired {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            formatter,
            "file transaction: another writer held the lock past the {:?} admission bound",
            self.bound
        )
    }
}

impl std::error::Error for AdmissionExpired {}

/// The admission bound behind `error`, when it is a contention timeout.
///
/// Returns `None` for every other failure, so a caller cannot mistake an
/// unrelated I/O error for a contention verdict.
pub(crate) fn admission_expired(error: &io::Error) -> Option<Duration> {
    use std::error::Error;

    let mut source: Option<&(dyn Error + 'static)> = error.source();
    if let Some(expired) = error
        .get_ref()
        .and_then(|inner| inner.downcast_ref::<AdmissionExpired>())
    {
        return Some(expired.bound());
    }
    while let Some(error) = source {
        if let Some(expired) = error.downcast_ref::<AdmissionExpired>() {
            return Some(expired.bound());
        }
        source = error.source();
    }
    None
}

#[derive(Debug, Clone, Copy)]
enum FileTransactionPermissions {
    OwnerOnly,
    Inherited,
}

#[derive(Debug, Clone)]
pub(crate) struct FileTransaction {
    path: PathBuf,
    permissions: FileTransactionPermissions,
    wait: Duration,
}

impl FileTransaction {
    pub(crate) fn private(resource_path: &Path) -> Self {
        Self::new(
            resource_path,
            FileTransactionPermissions::OwnerOnly,
            Duration::from_secs(120),
        )
    }

    pub(crate) fn ordinary(resource_path: &Path, wait: Duration) -> Self {
        Self::new(resource_path, FileTransactionPermissions::Inherited, wait)
    }

    fn new(resource_path: &Path, permissions: FileTransactionPermissions, wait: Duration) -> Self {
        let mut lock_path = resource_path.as_os_str().to_owned();
        lock_path.push(LOCK_SUFFIX);
        Self {
            path: lock_path.into(),
            permissions,
            wait,
        }
    }

    #[cfg(test)]
    pub(crate) fn path(&self) -> &Path {
        &self.path
    }

    pub(crate) fn with_lock<T, E>(
        &self,
        operation: impl FnOnce() -> Result<T, E>,
        map_error: impl Fn(io::Error) -> E,
    ) -> Result<T, E> {
        self.prepare_coordinator().map_err(&map_error)?;
        let mut connection = Connection::open(&self.path)
            .map_err(|source| self.lock_error(source))
            .map_err(&map_error)?;
        connection
            .busy_timeout(self.wait)
            .map_err(|source| self.lock_error(source))
            .map_err(&map_error)?;
        connection
            .execute_batch("PRAGMA journal_mode=DELETE;")
            .map_err(|source| self.lock_error(source))
            .map_err(&map_error)?;
        let transaction = connection
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|source| self.lock_error(source))
            .map_err(&map_error)?;
        let value = operation()?;
        transaction
            .commit()
            .map_err(|source| self.lock_error(source))
            .map_err(map_error)?;
        Ok(value)
    }

    /// Name the admission bound whenever the failure was contention, so the
    /// error says which wait this caller chose rather than only that it waited.
    fn lock_error(&self, error: rusqlite::Error) -> io::Error {
        if matches!(
            error.sqlite_error_code(),
            Some(ErrorCode::DatabaseBusy | ErrorCode::DatabaseLocked)
        ) {
            io::Error::new(
                io::ErrorKind::TimedOut,
                AdmissionExpired { bound: self.wait },
            )
        } else {
            sqlite_error(error)
        }
    }

    fn prepare_coordinator(&self) -> io::Result<()> {
        if let Some(parent) = self.path.parent() {
            std::fs::create_dir_all(parent)?;
            if matches!(self.permissions, FileTransactionPermissions::OwnerOnly) {
                burin_tui_util::private_state::restrict_dir_to_owner(parent);
            }
        }
        let mut options = std::fs::OpenOptions::new();
        options.create(true).read(true).write(true).truncate(false);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            if matches!(self.permissions, FileTransactionPermissions::OwnerOnly) {
                options.mode(0o600);
            }
        }
        options.open(&self.path)?;
        if matches!(self.permissions, FileTransactionPermissions::OwnerOnly) {
            burin_tui_util::private_state::restrict_file_to_owner(&self.path);
        }
        Ok(())
    }
}

fn sqlite_error(error: rusqlite::Error) -> io::Error {
    io::Error::other(format!("file transaction: {error}"))
}
