//! The Studio seed store: retained workspace seeds under `studio/seeds/` in
//! Burin's home, and the record of which runs still use them.
//!
//! A Studio run directory can live anywhere, so the store cannot find the runs
//! that use a seed by looking for them. Each run that saves a seed records its
//! directory beside the seed instead (`<seed>.owners`), and a seed is in use
//! while one of those runs still names it in its `studio-run.json`. Beside it
//! too is the project the seed was copied from (`<seed>.origin`), so a replay
//! can ask whether that project is trusted without believing the recording.
//!
//! [`prune`] removes every other seed. It keeps a seed whose workspace lease is
//! held, because a run is restoring or forking it, and a seed without an owner
//! record younger than [`UNOWNED_GRACE`], because a capture still copying it, or
//! an unrecorded branch a verifier is about to inspect, has no owner yet.

use std::fs::File;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use anyhow::{Context, Result};
use burin_tui_util::workspace_trust::{allows_project_programs, normalized_project_root};
use serde::{Deserialize, Serialize};

use super::StudioRunFile;

/// Harn names each seed's private storage directory with this prefix.
const SEED_PREFIX: &str = "harn-replay-";
const OWNERS_SUFFIX: &str = ".owners";
const ORIGIN_SUFFIX: &str = ".origin";
/// Harn locks this file in a seed directory while a run holds the seed.
const LEASE_FILE: &str = "workspace.lease";
/// How long a seed no run ever named is kept before it may be removed.
pub(super) const UNOWNED_GRACE: Duration = Duration::from_secs(24 * 60 * 60);

/// What one [`prune`] pass did.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct PruneReport {
    pub removed: usize,
    pub reclaimed_bytes: u64,
    pub kept: usize,
}

impl PruneReport {
    /// The line a person reads, or `None` when nothing was removed.
    #[must_use]
    pub fn notice(&self) -> Option<String> {
        (self.removed > 0).then(|| {
            let noun = if self.removed == 1 { "copy" } else { "copies" };
            format!(
                "Studio removed {} unused workspace {noun} ({}).",
                self.removed,
                human_bytes(self.reclaimed_bytes)
            )
        })
    }
}

/// The project a seed was copied from.
#[derive(Clone, Debug, Deserialize, Serialize)]
pub(super) struct SeedOrigin {
    pub project: PathBuf,
    /// Whether the project was trusted when the run that saved the seed
    /// started. It only explains a replay that stopped. It grants nothing.
    pub trusted: bool,
}

impl SeedOrigin {
    /// `project` with the trust it has now.
    pub(super) fn now(project: &Path) -> Self {
        let project = PathBuf::from(normalized_project_root(&project.to_string_lossy()));
        let trusted = allows_project_programs(&project);
        Self { project, trusted }
    }
}

pub(super) fn record_origin(seed: &Path, origin: &SeedOrigin) -> Result<()> {
    let path = beside(seed, ORIGIN_SUFFIX);
    burin_tui_durable_file::replace_private(&path, &serde_json::to_vec(origin)?)
        .with_context(|| format!("write {}", path.display()))
}

/// The recorded origin of `seed`, when it is one of `storage`'s own. A seed
/// from anywhere else, or one without a readable origin, has none.
pub(super) fn origin(storage: &Path, seed: &Path) -> Option<SeedOrigin> {
    let seed = seed.canonicalize().ok()?;
    if seed.parent() != Some(storage) {
        return None;
    }
    let text = burin_tui_durable_file::read_to_string(beside(&seed, ORIGIN_SUFFIX)).ok()?;
    serde_json::from_str(&text).ok()
}

/// Record that the run in `run_dir` uses `seed`, so [`prune`] keeps it.
pub(super) fn record_owner(seed: &Path, run_dir: &Path) -> Result<()> {
    let run_dir = run_dir
        .canonicalize()
        .with_context(|| format!("resolve {}", run_dir.display()))?;
    let serialized = run_dir
        .to_str()
        .context("the recording directory is not valid UTF-8")?;
    anyhow::ensure!(
        !serialized.contains(['\n', '\r']),
        "the recording directory cannot be represented in the seed owner index"
    );
    let path = beside(seed, OWNERS_SUFFIX);
    if owners(&path)?.is_some_and(|owners| owners.contains(&run_dir)) {
        return Ok(());
    }
    let mut file = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&path)
        .with_context(|| format!("open {}", path.display()))?;
    writeln!(file, "{serialized}").with_context(|| format!("write {}", path.display()))
}

/// Read recording references through the same owner index that retains seeds.
/// An incomplete or unreadable index never certifies that no recording needs a package.
pub(super) fn recorded_pipeline_roots(storage: &Path) -> Result<Vec<PathBuf>> {
    let entries = match std::fs::read_dir(storage) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error).context("read Studio recording owner index"),
    };
    let mut roots = Vec::new();
    for entry in entries {
        let entry = entry.context("read Studio owner entry")?;
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if !name.starts_with(SEED_PREFIX) || !name.ends_with(OWNERS_SUFFIX) {
            continue;
        }
        let directories = owners(&entry.path())?
            .context("Studio recording owner index disappeared during the census")?;
        for directory in directories {
            let Some(run) = recorded_run(&directory)? else {
                continue;
            };
            let root = run.pipeline_root;
            anyhow::ensure!(root.is_absolute(), "recorded pipeline root is not absolute");
            if !roots.contains(&root) {
                roots.push(root);
            }
        }
    }
    Ok(roots)
}

/// Remove every seed in `storage` that no run uses, and report what it freed.
/// A seed that cannot be inspected or removed is kept.
pub fn prune(storage: &Path, now: SystemTime) -> PruneReport {
    let mut report = PruneReport::default();
    let Ok(entries) = std::fs::read_dir(storage) else {
        return report;
    };
    for entry in entries.flatten() {
        let seed = entry.path();
        let is_seed = entry.file_name().to_string_lossy().starts_with(SEED_PREFIX)
            && entry.file_type().is_ok_and(|kind| kind.is_dir());
        if !is_seed {
            continue;
        }
        match remove_if_unused(&seed, now) {
            Some(bytes) => {
                report.removed += 1;
                report.reclaimed_bytes += bytes;
            }
            None => report.kept += 1,
        }
    }
    report
}

/// Remove `seed` and the records beside it when no run uses it; the bytes freed.
fn remove_if_unused(seed: &Path, now: SystemTime) -> Option<u64> {
    let owners_path = beside(seed, OWNERS_SUFFIX);
    let canonical = seed.canonicalize().ok()?;
    // Claim the seed before reading owners, so a finishing recording cannot
    // release its lease between the census and removal.
    let lease = File::options()
        .read(true)
        .write(true)
        .open(seed.join(LEASE_FILE));
    let _held = match lease {
        Ok(file) => {
            file.try_lock().ok()?;
            Some(file)
        }
        // A seed whose capture died before taking its lease has no holder.
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
        Err(_) => return None,
    };
    // Both sides resolved, so a home reached through a symlink still matches.
    let recorded = owners(&owners_path).ok()?;
    for directory in recorded.iter().flatten() {
        let Some(run) = recorded_run(directory).ok()? else {
            continue;
        };
        if run.workspace.storage_path().canonicalize().ok()? == canonical {
            return None;
        }
    }
    let created = std::fs::metadata(seed)
        .and_then(|meta| meta.modified())
        .ok()?;
    if recorded.is_none() && now.duration_since(created).unwrap_or_default() < UNOWNED_GRACE {
        return None;
    }
    let bytes = tree_bytes(seed);
    remove_tree(seed).ok()?;
    let _ = std::fs::remove_file(owners_path);
    let _ = std::fs::remove_file(beside(seed, ORIGIN_SUFFIX));
    Some(bytes)
}

/// Remove `root`. A read-only directory in the copy (a Go module cache, for
/// one) refuses the first attempt, so make every directory writable and retry.
fn remove_tree(root: &Path) -> std::io::Result<()> {
    match std::fs::remove_dir_all(root) {
        Err(error) if error.kind() == std::io::ErrorKind::PermissionDenied => {
            make_dirs_writable(root);
            std::fs::remove_dir_all(root)
        }
        result => result,
    }
}

fn make_dirs_writable(root: &Path) {
    let mut pending = vec![root.to_path_buf()];
    while let Some(dir) = pending.pop() {
        if let Ok(meta) = dir.symlink_metadata() {
            let mut permissions = meta.permissions();
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt as _;
                permissions.set_mode(permissions.mode() | 0o700);
            }
            #[cfg(not(unix))]
            permissions.set_readonly(false);
            let _ = std::fs::set_permissions(&dir, permissions);
        }
        let Ok(entries) = std::fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            if entry.file_type().is_ok_and(|kind| kind.is_dir()) {
                pending.push(entry.path());
            }
        }
    }
}

fn beside(seed: &Path, suffix: &str) -> PathBuf {
    let mut name = seed.file_name().unwrap_or_default().to_os_string();
    name.push(suffix);
    seed.with_file_name(name)
}

fn owners(path: &Path) -> Result<Option<Vec<PathBuf>>> {
    match path.symlink_metadata() {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error).context("inspect Studio recording owner index"),
        Ok(metadata) => {
            anyhow::ensure!(
                metadata.is_file(),
                "Studio owner index is not a regular file"
            )
        }
    }
    let body =
        burin_tui_durable_file::read_to_string(path).context("read Studio recording owners")?;
    anyhow::ensure!(
        !body.is_empty() && body.ends_with('\n'),
        "Studio recording owner index has an incomplete final entry"
    );
    let mut owners = Vec::new();
    for line in body.lines() {
        let owner = PathBuf::from(line);
        anyhow::ensure!(
            owner.is_absolute(),
            "Studio recording owner is not an absolute path"
        );
        owners.push(owner);
    }
    Ok(Some(owners))
}

fn recorded_run(directory: &Path) -> Result<Option<StudioRunFile>> {
    let path = directory.join(super::RUN_FILE_NAME);
    match path.symlink_metadata() {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error).context("inspect retained Studio recording"),
        Ok(metadata) => {
            anyhow::ensure!(metadata.is_file(), "Studio recording is not a regular file")
        }
    }
    StudioRunFile::load(directory).map(Some)
}

/// Regular-file bytes under `root`, not following links.
fn tree_bytes(root: &Path) -> u64 {
    let mut total = 0;
    let mut pending = vec![root.to_path_buf()];
    while let Some(dir) = pending.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let Ok(meta) = entry.path().symlink_metadata() else {
                continue;
            };
            if meta.is_dir() {
                pending.push(entry.path());
            } else if meta.is_file() {
                total += meta.len();
            }
        }
    }
    total
}

fn human_bytes(bytes: u64) -> String {
    const UNITS: [&str; 4] = ["bytes", "KB", "MB", "GB"];
    let mut value = bytes as f64;
    let mut unit = 0;
    while value >= 1000.0 && unit < UNITS.len() - 1 {
        value /= 1000.0;
        unit += 1;
    }
    if unit == 0 {
        format!("{bytes} bytes")
    } else {
        format!("{value:.1} {}", UNITS[unit])
    }
}
