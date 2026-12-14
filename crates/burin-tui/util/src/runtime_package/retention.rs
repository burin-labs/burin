//! Ownership and process leases for staged runtime packages.

use std::fs::{self, File, OpenOptions};
use std::path::{Path, PathBuf};

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

pub(super) const METADATA: &str = ".burin-runtime-package.json";
const LEASE: &str = ".burin-runtime-package.lease";
const SCHEMA: &str = "burin.runtime_package_retention.v1";

pub(super) fn package_id(content_digest: &str) -> String {
    // Older binaries never take leases. Keep their package paths outside the
    // namespace that collection can certify as process-leased.
    let mut digest = Sha256::new();
    digest.update(SCHEMA.as_bytes());
    digest.update([0]);
    digest.update(content_digest.as_bytes());
    hex::encode(digest.finalize())
}

/// The recording owner's complete view of retained pipeline roots.
pub enum RecordingReferences {
    Complete(Vec<PathBuf>),
    Unmeasured(String),
}

/// Every recognized package is either removed, retained, or unmeasured.
#[derive(Debug, Default)]
pub struct PruneReport {
    pub removed: Vec<PathBuf>,
    pub kept: Vec<PathBuf>,
    pub unmeasured: Vec<(PathBuf, String)>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Installation {
    pipeline_root: PathBuf,
    owned_digest: String,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Metadata {
    schema: String,
    package: String,
    installations: Vec<Installation>,
}

pub(super) struct Store {
    pub root: PathBuf,
    _lock: File,
}

impl Store {
    pub fn open(root: &Path) -> Result<Self> {
        fs::create_dir_all(root)?;
        anyhow::ensure!(
            fs::symlink_metadata(root)?.is_dir(),
            "runtime package store must be a real directory"
        );
        let mut lock_name = root
            .file_name()
            .context("runtime package store has no name")?
            .to_os_string();
        lock_name.push(".lock");
        let lock = lock_file(&root.with_file_name(lock_name))?;
        lock.lock().context("lock runtime package store")?;
        Ok(Self {
            root: root.canonicalize()?,
            _lock: lock,
        })
    }

    pub fn lease(&self, package: &Path) -> Result<File> {
        self.validate_package(package)?;
        let file = lock_file(&package.join(LEASE))?;
        file.lock_shared().context("lease runtime package")?;
        Ok(file)
    }

    pub fn repair_lease(&self, package: &Path) -> Result<File> {
        self.validate_package(package)?;
        let file = lock_file(&package.join(LEASE))?;
        file.try_lock()
            .context("a running process still uses the modified runtime package")?;
        Ok(file)
    }

    pub fn record_installation(
        &self,
        package: &Path,
        pipeline_root: &Path,
        owned_digest: String,
    ) -> Result<()> {
        self.validate_package(package)?;
        let path = package.join(METADATA);
        let package_id = package_name(package).context("invalid runtime package name")?;
        let mut metadata = match burin_tui_durable_file::read(&path) {
            Ok(bytes) => serde_json::from_slice::<Metadata>(&bytes)?,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Metadata {
                schema: SCHEMA.into(),
                package: package_id.clone(),
                installations: Vec::new(),
            },
            Err(error) => return Err(error.into()),
        };
        anyhow::ensure!(
            metadata.schema == SCHEMA && metadata.package == package_id,
            "runtime package retention identity is unmeasured"
        );
        metadata
            .installations
            .retain(|entry| entry.pipeline_root != pipeline_root);
        metadata.installations.push(Installation {
            pipeline_root: pipeline_root.to_path_buf(),
            owned_digest,
        });
        burin_tui_durable_file::replace_json(&path, &metadata)?;
        Ok(())
    }

    pub fn prune(&self, recordings: impl FnOnce() -> RecordingReferences) -> PruneReport {
        let mut report = PruneReport::default();
        let mut candidates = Vec::new();
        let entries = match fs::read_dir(&self.root) {
            Ok(entries) => entries,
            Err(error) => {
                report
                    .unmeasured
                    .push((self.root.clone(), error.to_string()));
                return report;
            }
        };
        for entry in entries {
            let entry = match entry {
                Ok(entry) => entry,
                Err(error) => {
                    report
                        .unmeasured
                        .push((self.root.clone(), error.to_string()));
                    continue;
                }
            };
            let package = entry.path();
            if package_name(&package).is_none() {
                continue;
            }
            match self.collection_lease(&package) {
                Ok(Some(lease)) => candidates.push((package, lease)),
                Ok(None) => report.kept.push(package),
                Err(error) => report.unmeasured.push((package, error.to_string())),
            }
        }
        // Claim every candidate before reading recordings. A process can finish
        // writing its recording as it releases its lease; that package stays kept.
        let references = recordings();
        for (package, _lease) in candidates {
            match self.remove_if_unused(&package, &references) {
                Ok(true) => report.removed.push(package),
                Ok(false) => report.kept.push(package),
                Err(error) => report.unmeasured.push((package, error.to_string())),
            }
        }
        report
    }

    fn collection_lease(&self, package: &Path) -> Result<Option<File>> {
        self.validate_package(package)?;
        let lease = lock_file(&package.join(LEASE))?;
        match lease.try_lock() {
            Ok(()) => Ok(Some(lease)),
            Err(std::fs::TryLockError::WouldBlock) => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    fn remove_if_unused(&self, package: &Path, references: &RecordingReferences) -> Result<bool> {
        self.validate_package(package)?;
        let roots = match references {
            RecordingReferences::Complete(roots) => roots,
            RecordingReferences::Unmeasured(reason) => anyhow::bail!("recordings: {reason}"),
        };
        if roots.iter().any(|root| root == &package.join("pipelines")) {
            return Ok(false);
        }
        let metadata: Metadata = serde_json::from_slice(
            &burin_tui_durable_file::read(package.join(METADATA))
                .context("runtime package has no measured installation ownership")?,
        )?;
        anyhow::ensure!(
            metadata.schema == SCHEMA
                && Some(&metadata.package) == package_name(package).as_ref()
                && !metadata.installations.is_empty(),
            "runtime package retention identity is unmeasured"
        );
        for installation in metadata.installations {
            if super::installed_owned_digest(&installation.pipeline_root)?
                .is_some_and(|digest| digest == installation.owned_digest)
            {
                return Ok(false);
            }
        }
        fs::remove_dir_all(package).context("remove unused runtime package")?;
        Ok(true)
    }

    fn validate_package(&self, package: &Path) -> Result<()> {
        anyhow::ensure!(
            package.parent() == Some(self.root.as_path())
                && package_name(package).is_some()
                && fs::symlink_metadata(package)?.is_dir(),
            "runtime package is not a real package directory in this store"
        );
        Ok(())
    }
}

fn package_name(package: &Path) -> Option<String> {
    let name = package.file_name()?.to_str()?;
    (name.len() == 64
        && name
            .bytes()
            .all(|byte| byte.is_ascii_hexdigit() && !byte.is_ascii_uppercase()))
    .then(|| name.to_string())
}

pub(super) fn is_staged_pipeline_root(store: &Path, pipeline_root: &Path) -> bool {
    let Some(package) = pipeline_root.parent() else {
        return false;
    };
    package_name(package).is_some()
        && store.canonicalize().ok().as_deref() == package.parent()
        && pipeline_root
            .file_name()
            .is_some_and(|name| name == "pipelines")
}

fn lock_file(path: &Path) -> Result<File> {
    let mut options = OpenOptions::new();
    options.create(true).truncate(false).read(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt as _;
        options.mode(0o600).custom_flags(libc::O_NOFOLLOW);
    }
    match fs::symlink_metadata(path) {
        Ok(metadata) => anyhow::ensure!(
            metadata.is_file(),
            "runtime package lock is not a regular file"
        ),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(error.into()),
    }
    let file = options.open(path)?;
    anyhow::ensure!(
        file.metadata()?.is_file(),
        "runtime package lock is not a regular file"
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt as _;
        let metadata = file.metadata()?;
        anyhow::ensure!(
            metadata.uid() == unsafe { libc::geteuid() } && metadata.nlink() == 1,
            "runtime package lock ownership is unmeasured"
        );
    }
    Ok(file)
}
