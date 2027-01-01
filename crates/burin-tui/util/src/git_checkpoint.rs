//! Git-backed run checkpoints shared by headless and interactive sessions.
//!
//! Checkpoints use a private Git object/ref database under
//! `.burin/checkpoints/store.git`. The private store reads unchanged base
//! objects through Git's alternates mechanism, while every object created for a
//! dirty snapshot is written outside the user's Git database. This keeps
//! checkpoint refs invisible to third-party Git clients and makes pruning
//! checkpoint objects safe and complete.

use std::collections::HashSet;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::json;

static CHECKPOINT_COUNTER: AtomicU64 = AtomicU64::new(0);
const CHECKPOINT_RETENTION_COUNT: usize = 100;
const CHECKPOINT_RETENTION_AGE_MS: u128 = 30 * 24 * 60 * 60 * 1_000;
const CHECKPOINT_STORE_DIR: &str = "store.git";

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CheckpointStorage {
    #[default]
    UserRepository,
    Isolated,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct GitCheckpoint {
    pub id: String,
    pub repo_root: PathBuf,
    pub base_head: String,
    pub checkpoint_commit: String,
    pub ref_name: String,
    #[serde(default)]
    pub storage: CheckpointStorage,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub migration_pack: Option<String>,
    pub metadata_path: PathBuf,
    pub created_at_epoch_ms: u128,
    pub source: String,
    pub dirty_status: String,
}

/// The source string recorded on the checkpoint a revert takes of the tree it
/// is about to overwrite. Reverting that checkpoint is the undo.
pub const PRE_REVERT_SOURCE: &str = "pre-revert";

/// What a revert will change, and therefore the only thing it may touch.
///
/// A checkpoint stores a whole-tree snapshot, but a revert is not a whole-tree
/// assignment: it is the difference between that snapshot and the tree as it
/// stands now. Computing that difference up front gives the operation a
/// declared blast radius — the plan — which is what makes it previewable,
/// confirmable, and bounded. Paths absent from the plan are never opened,
/// rewritten, or deleted, so work the checkpoint never captured (a colleague's
/// untracked scratch file, an ignored build tree, Burin's own checkpoint store)
/// cannot be collateral.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RevertPlan {
    pub checkpoint: GitCheckpoint,
    /// Tree hash of the working tree this plan was computed against. Rechecked
    /// under the lifecycle lock so a tree that moved between preview and apply
    /// is refused rather than reverted against a stale blast radius.
    pub observed_tree: String,
    /// Paths whose content the checkpoint restores: changed since the
    /// checkpoint, or deleted since and present in it.
    pub restore_paths: Vec<String>,
    /// Paths that exist now and not in the checkpoint. The revert deletes them.
    pub delete_paths: Vec<String>,
    /// Changed submodule pointers. Burin does not rewrite submodule working
    /// trees, so a revert reports these and leaves them alone (#4286).
    pub skipped_submodule_paths: Vec<String>,
    /// Set when HEAD moved after the checkpoint was taken. A revert restores
    /// file contents and never moves a branch, so those commits survive.
    pub head_moved_to: Option<String>,
}

impl RevertPlan {
    /// True when the working tree already matches the checkpoint, so applying
    /// the plan would change nothing.
    #[must_use]
    pub fn is_noop(&self) -> bool {
        self.restore_paths.is_empty() && self.delete_paths.is_empty()
    }

    /// Paths this revert destroys content at: overwritten plus deleted. This is
    /// the number a confirmation prompt must put in front of the user.
    #[must_use]
    pub fn overwritten_path_count(&self) -> usize {
        self.restore_paths.len() + self.delete_paths.len()
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GitCheckpointRestore {
    pub checkpoint: GitCheckpoint,
    /// Checkpoint taken of the pre-revert tree. Reverting it undoes this
    /// revert, including files the revert deleted.
    pub safety_checkpoint_id: String,
    pub restored_paths: Vec<String>,
    pub deleted_paths: Vec<String>,
    pub skipped_submodule_paths: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GitCheckpointList {
    pub checkpoints: Vec<GitCheckpoint>,
    pub invalid_metadata_count: usize,
    pub disk_usage_bytes: u64,
}

pub fn create_checkpoint(
    project_root: impl AsRef<Path>,
    source: &str,
) -> Result<GitCheckpoint, String> {
    crate::project_git::require_trust(project_root.as_ref())?;
    let repo_root = git_repo_root(project_root.as_ref())?;
    let _lock = CheckpointLock::acquire(&repo_root)?;
    let checkpoint = create_checkpoint_locked(&repo_root, source)?;
    enforce_retention(&repo_root)?;
    Ok(checkpoint)
}

/// Snapshot the working tree. The caller must already hold the lifecycle lock
/// and is responsible for running retention afterwards, so a revert can take
/// its safety checkpoint without deadlocking on the lock or letting retention
/// evict the checkpoint it is about to read from.
fn create_checkpoint_locked(repo_root: &Path, source: &str) -> Result<GitCheckpoint, String> {
    let repo_root = repo_root.to_path_buf();
    let base_head = git_stdout(&repo_root, &["rev-parse", "--verify", "HEAD"], None)?;
    // Provider preflight can bootstrap Harn before the agent driver prepares
    // its state directory. Prepare the generated ignore markers for ordinary
    // Git visibility; snapshot selection independently excludes runtime state.
    crate::paths::prepare_harn_workspace_state(&repo_root);
    let dirty_status = git_stdout(&repo_root, &["status", "--short"], None)?;
    let store = ensure_checkpoint_store(&repo_root)?;
    let now = epoch_millis();
    let id = next_checkpoint_id(now);
    let ref_name = checkpoint_ref_name(&id);
    let index = TempIndex::new(&id);
    let index_env = Some(index.path());

    let tree = snapshot::source_tree(&repo_root, &store, &base_head, index_env)?;
    let message = format!("burin checkpoint {id}\n\nsource: {source}\nbase: {base_head}\n");
    let checkpoint_commit = checkpoint_snapshot_git_stdout_with_checkpoint_identity(
        &repo_root,
        &store,
        &["commit-tree", &tree, "-p", &base_head, "-m", &message],
        index_env,
    )?;
    checkpoint_git_stdout(
        &repo_root,
        &store,
        &["update-ref", &ref_name, &checkpoint_commit],
        None,
    )?;

    let metadata_path = checkpoint_metadata_path(&repo_root, &id);
    let checkpoint = GitCheckpoint {
        id,
        repo_root: repo_root.clone(),
        base_head,
        checkpoint_commit,
        ref_name,
        storage: CheckpointStorage::Isolated,
        migration_pack: None,
        metadata_path,
        created_at_epoch_ms: now,
        source: source.to_string(),
        dirty_status,
    };
    if let Err(error) = persist_checkpoint_metadata(&checkpoint) {
        let _ = checkpoint_git_stdout(
            &repo_root,
            &store,
            &["update-ref", "-d", &checkpoint.ref_name],
            None,
        );
        let _ = checkpoint_git_stdout(&repo_root, &store, &["gc", "--prune=now", "--quiet"], None);
        return Err(error);
    }
    Ok(checkpoint)
}

pub fn list_checkpoints(project_root: impl AsRef<Path>) -> Result<GitCheckpointList, String> {
    let repo_root = git_repo_root(project_root.as_ref())?;
    // Inspection must not migrate, prune, or create durable state. Lifecycle
    // mutations already enforce retention under their own exclusive lock.
    list_checkpoints_without_retention(&repo_root)
}

/// Whether checkpoints are available here at all. A folder that is not trusted
/// yet is read-only, a workspace outside Git has
/// nowhere to store one, and a repository with no commit yet has no base to
/// take one from; callers treat both as an ordinary state rather than a failure.
/// A store that would be reached through a link is refused, which must not hold
/// back every prompt; `burin_dir::linked_records_notice` says so once.
#[must_use]
pub fn checkpoints_available(project_root: impl AsRef<Path>) -> bool {
    let root = project_root.as_ref();
    crate::workspace_trust::allows_project_programs(root)
        && is_git_worktree(root)
        && linked_store(root).is_none()
        && crate::project_git::project_git(root)
            .args(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"])
            .output()
            .is_ok_and(|output| output.status.success())
}

/// The link, if any, on the way to this repository's checkpoint store.
#[must_use]
pub fn linked_store(project_root: impl AsRef<Path>) -> Option<PathBuf> {
    let repo_root = git_repo_root(project_root.as_ref()).ok()?;
    crate::burin_dir::linked_folder(
        repo_root,
        Path::new("checkpoints").join(CHECKPOINT_STORE_DIR),
    )
}

#[must_use]
pub fn is_git_worktree(project_root: impl AsRef<Path>) -> bool {
    crate::project_git::project_git(project_root.as_ref())
        .args(["rev-parse", "--is-inside-work-tree"])
        .output()
        .is_ok_and(|output| {
            output.status.success() && String::from_utf8_lossy(&output.stdout).trim() == "true"
        })
}

pub fn list_checkpoints_if_git(
    project_root: impl AsRef<Path>,
) -> Result<Option<GitCheckpointList>, String> {
    if !is_git_worktree(project_root.as_ref()) {
        return Ok(None);
    }
    list_checkpoints(project_root).map(Some)
}

fn list_checkpoints_without_retention(repo_root: &Path) -> Result<GitCheckpointList, String> {
    let metadata_dir = repo_root.join(".burin").join("checkpoints");
    if !metadata_dir.exists() {
        return Ok(GitCheckpointList {
            checkpoints: Vec::new(),
            invalid_metadata_count: 0,
            disk_usage_bytes: 0,
        });
    }

    let entries = std::fs::read_dir(&metadata_dir).map_err(|error| {
        format!(
            "could not read checkpoint dir {}: {error}",
            metadata_dir.display()
        )
    })?;
    let mut checkpoints = Vec::new();
    let mut invalid_metadata_count = 0;
    for entry in entries {
        let Ok(entry) = entry else {
            invalid_metadata_count += 1;
            continue;
        };
        let path = entry.path();
        if path.extension().and_then(|value| value.to_str()) != Some("json") {
            continue;
        }
        let Some(id) = path.file_stem().and_then(|value| value.to_str()) else {
            invalid_metadata_count += 1;
            continue;
        };
        match load_checkpoint(repo_root, id) {
            Ok(checkpoint) => checkpoints.push(checkpoint),
            Err(_) => invalid_metadata_count += 1,
        }
    }
    checkpoints.sort_by(|left, right| {
        right
            .created_at_epoch_ms
            .cmp(&left.created_at_epoch_ms)
            .then_with(|| right.id.cmp(&left.id))
    });
    Ok(GitCheckpointList {
        checkpoints,
        invalid_metadata_count,
        disk_usage_bytes: directory_size(&metadata_dir)?,
    })
}

pub fn load_checkpoint(
    project_root: impl AsRef<Path>,
    checkpoint_id: &str,
) -> Result<GitCheckpoint, String> {
    let repo_root = git_repo_root(project_root.as_ref())?;
    let id = sanitize_checkpoint_id(checkpoint_id)?;
    let path = checkpoint_metadata_path(&repo_root, &id);
    let raw = std::fs::read_to_string(&path).map_err(|error| {
        format!(
            "could not read checkpoint metadata {}: {error}",
            path.display()
        )
    })?;
    let mut checkpoint: GitCheckpoint = serde_json::from_str(&raw)
        .map_err(|error| format!("invalid checkpoint metadata: {error}"))?;
    checkpoint.metadata_path = path;
    if checkpoint.repo_root != repo_root {
        return Err(format!(
            "checkpoint {} belongs to {}, not {}",
            checkpoint.id,
            checkpoint.repo_root.display(),
            repo_root.display()
        ));
    }
    if checkpoint.id != id {
        return Err(format!(
            "checkpoint metadata id {} does not match requested {}",
            checkpoint.id, id
        ));
    }
    let expected_ref = checkpoint_ref_name(&id);
    if checkpoint.ref_name != expected_ref {
        return Err(format!(
            "checkpoint {} metadata points at {}, expected {}",
            checkpoint.id, checkpoint.ref_name, expected_ref
        ));
    }
    Ok(checkpoint)
}

/// Compute what reverting to `checkpoint_id` would change, without changing
/// anything. Callers show this to the user and pass it back to [`apply_revert`]
/// once the user has agreed to it.
pub fn plan_revert(
    project_root: impl AsRef<Path>,
    checkpoint_id: &str,
) -> Result<RevertPlan, String> {
    crate::project_git::require_trust(project_root.as_ref())?;
    let repo_root = git_repo_root(project_root.as_ref())?;
    let _lock = CheckpointLock::acquire(&repo_root)?;
    plan_revert_locked(&repo_root, checkpoint_id)
}

fn plan_revert_locked(repo_root: &Path, checkpoint_id: &str) -> Result<RevertPlan, String> {
    let checkpoint = load_checkpoint(repo_root, checkpoint_id)?;
    verify_checkpoint_objects(&checkpoint)?;
    let store = ensure_checkpoint_store(repo_root)?;
    let observed_tree = snapshot_working_tree(repo_root, &store)?;
    let changes = diff_checkpoint_against_tree(
        repo_root,
        &store,
        &checkpoint.checkpoint_commit,
        &observed_tree,
    )?;
    let head = git_stdout(repo_root, &["rev-parse", "--verify", "HEAD"], None)?;
    Ok(RevertPlan {
        head_moved_to: (head != checkpoint.base_head).then_some(head),
        checkpoint,
        observed_tree,
        restore_paths: changes.restore_paths,
        delete_paths: changes.delete_paths,
        skipped_submodule_paths: changes.submodule_paths,
    })
}

/// Apply exactly the paths named in `plan`, after first checkpointing the tree
/// the plan is about to overwrite.
///
/// Three properties make this safe where a whole-tree reset was not. The
/// pre-revert checkpoint captures the current tree — including untracked files
/// the revert is about to delete — so the operation is undoable rather than
/// terminal. The path set comes from the plan, so nothing outside the declared
/// blast radius is touched. And no branch ref is moved, so commits made after
/// the checkpoint survive a revert of the files.
pub fn apply_revert(plan: &RevertPlan) -> Result<GitCheckpointRestore, String> {
    let repo_root = plan.checkpoint.repo_root.clone();
    let _lock = CheckpointLock::acquire(&repo_root)?;
    // Recompute under the lock: a plan the user approved against a tree that
    // has since moved describes a blast radius that no longer exists.
    let current = plan_revert_locked(&repo_root, &plan.checkpoint.id)?;
    if current.observed_tree != plan.observed_tree {
        return Err(format!(
            "the working tree changed after this revert was previewed \
             (tree {} is now {}); preview checkpoint {} again to see what it would change now",
            short_hash(&plan.observed_tree),
            short_hash(&current.observed_tree),
            plan.checkpoint.id
        ));
    }
    // Observe only after the locked stale-plan refusal, so a rejected preview
    // cannot create a receipt. Every product surface uses this same owner.
    let paths: Vec<PathBuf> = current
        .restore_paths
        .iter()
        .chain(&current.delete_paths)
        .map(|path| repo_root.join(path))
        .collect();
    let path_refs: Vec<&Path> = paths.iter().map(PathBuf::as_path).collect();
    let checkpoint_id = current.checkpoint.id.clone();
    let mut safety_id = None;
    crate::mutation_receipt::record_mutation(
        &repo_root,
        crate::mutation_receipt::MutationIntent {
            subsystem: "checkpoints",
            action: "revert",
            target_kind: "checkpoint",
            target_id: &checkpoint_id,
            scope: "project",
        },
        crate::mutation_receipt::ArtifactPlan::Known(&path_refs),
        |discovered| {
            let safety = create_checkpoint_locked(&repo_root, PRE_REVERT_SOURCE)
                .map_err(|error| anyhow::anyhow!(error))?;
            safety_id = Some(safety.id.clone());
            discovered.push(safety.metadata_path.clone());
            revert::apply(current, &safety).map_err(|error| anyhow::anyhow!(error))
        },
    )
    .map_err(|error| match safety_id {
        Some(id) => with_safety_checkpoint(error.to_string(), &id),
        None => error.to_string(),
    })
}

fn verify_checkpoint_objects(checkpoint: &GitCheckpoint) -> Result<(), String> {
    let ref_commit = checkpoint_ref_commit(checkpoint)?;
    if ref_commit != checkpoint.checkpoint_commit {
        return Err(format!(
            "checkpoint {} metadata commit {} does not match Git ref {} -> {}",
            checkpoint.id, checkpoint.checkpoint_commit, checkpoint.ref_name, ref_commit
        ));
    }
    checkpoint_object_stdout(
        checkpoint,
        &["cat-file", "-e", &checkpoint.checkpoint_commit],
    )
    .map(|_| ())
}

/// Write the current working tree to a tree object in the isolated store,
/// using the same `add -A` snapshot rules the checkpoint itself was built with
/// so the two are directly comparable.
fn snapshot_working_tree(repo_root: &Path, store: &Path) -> Result<String, String> {
    let head = git_stdout(repo_root, &["rev-parse", "--verify", "HEAD"], None)?;
    let index = TempIndex::new(&format!("plan-{}", next_checkpoint_id(epoch_millis())));
    let index_env = Some(index.path());
    snapshot::source_tree(repo_root, store, &head, index_env)
}

#[derive(Default)]
struct CheckpointTreeDelta {
    restore_paths: Vec<String>,
    delete_paths: Vec<String>,
    submodule_paths: Vec<String>,
}

fn diff_checkpoint_against_tree(
    repo_root: &Path,
    store: &Path,
    checkpoint_commit: &str,
    current_tree: &str,
) -> Result<CheckpointTreeDelta, String> {
    let raw = checkpoint_snapshot_git_bytes(
        repo_root,
        store,
        &[
            "diff",
            "--raw",
            "-z",
            "--no-renames",
            checkpoint_commit,
            current_tree,
        ],
        None,
    )?;
    let mut delta = CheckpointTreeDelta::default();
    let mut fields = raw.split(|byte| *byte == 0).filter(|f| !f.is_empty());
    while let Some(info) = fields.next() {
        let Some(path) = fields.next() else {
            return Err("git diff --raw -z ended with a record that has no path".to_string());
        };
        let info = std::str::from_utf8(info)
            .map_err(|_| "git diff --raw -z produced an unreadable record".to_string())?;
        // A path Burin cannot name exactly is a path Burin must not delete.
        let path = std::str::from_utf8(path).map_err(|_| {
            format!(
                "checkpoint comparison found a path that is not valid UTF-8; \
                 Burin will not revert a tree it cannot name exactly ({} bytes)",
                path.len()
            )
        })?;
        // An older checkpoint can contain state that new snapshots omit.
        // Selection governs restoration too, not only newly captured trees.
        if snapshot::is_runtime_path(path) {
            continue;
        }
        let mut parts = info.trim_start_matches(':').split_whitespace();
        let source_mode = parts.next().unwrap_or_default();
        let target_mode = parts.next().unwrap_or_default();
        let status = parts.nth(2).unwrap_or_default();
        if source_mode == GITLINK_MODE || target_mode == GITLINK_MODE {
            delta.submodule_paths.push(path.to_string());
            continue;
        }
        match status.chars().next() {
            // Present now, absent from the checkpoint: the revert removes it.
            Some('A') => delta.delete_paths.push(path.to_string()),
            // Everything else differs in content and the checkpoint has a copy.
            Some(_) => delta.restore_paths.push(path.to_string()),
            None => {}
        }
    }
    delta.restore_paths.sort();
    delta.delete_paths.sort();
    delta.submodule_paths.sort();
    Ok(delta)
}

const GITLINK_MODE: &str = "160000";

/// Attach the way back to an error raised after a revert began moving files.
fn with_safety_checkpoint(error: String, safety_checkpoint_id: &str) -> String {
    format!(
        "{error}. This revert was interrupted partway; your files from before it \
         are checkpoint {safety_checkpoint_id}."
    )
}

fn short_hash(hash: &str) -> &str {
    &hash[..hash.len().min(12)]
}

pub fn checkpoint_value(checkpoint: &GitCheckpoint) -> serde_json::Value {
    json!({
        "id": checkpoint.id,
        "repo_root": checkpoint.repo_root,
        "base_head": checkpoint.base_head,
        "checkpoint_commit": checkpoint.checkpoint_commit,
        "ref_name": checkpoint.ref_name,
        "storage": checkpoint.storage,
        "metadata_path": checkpoint.metadata_path,
        "created_at_epoch_ms": checkpoint.created_at_epoch_ms,
        "source": checkpoint.source,
        "dirty": !checkpoint.dirty_status.trim().is_empty(),
    })
}

#[must_use]
pub fn format_disk_usage(bytes: u64) -> String {
    const KIB: u64 = 1_024;
    const MIB: u64 = KIB * 1_024;
    const GIB: u64 = MIB * 1_024;
    if bytes >= GIB {
        return format!("{:.1} GiB", bytes as f64 / GIB as f64);
    }
    if bytes >= MIB {
        return format!("{:.1} MiB", bytes as f64 / MIB as f64);
    }
    if bytes >= KIB {
        return format!("{:.1} KiB", bytes as f64 / KIB as f64);
    }
    format!("{bytes} B")
}

fn persist_checkpoint_metadata(checkpoint: &GitCheckpoint) -> Result<(), String> {
    crate::burin_dir::ensure_project_burin_subdir(&checkpoint.repo_root, "checkpoints").map_err(
        |error| {
            format!(
                "could not create checkpoint dir {}: {error}",
                checkpoint.metadata_path.display()
            )
        },
    )?;
    let raw = serde_json::to_string_pretty(checkpoint)
        .map_err(|error| format!("could not serialize checkpoint metadata: {error}"))?
        + "\n";
    std::fs::write(&checkpoint.metadata_path, raw).map_err(|error| {
        format!(
            "could not write checkpoint metadata {}: {error}",
            checkpoint.metadata_path.display()
        )
    })
}

fn checkpoint_metadata_path(repo_root: &Path, id: &str) -> PathBuf {
    repo_root
        .join(".burin")
        .join("checkpoints")
        .join(format!("{id}.json"))
}

fn checkpoint_ref_name(id: &str) -> String {
    format!("refs/burin/checkpoints/{id}")
}

fn checkpoint_ref_commit(checkpoint: &GitCheckpoint) -> Result<String, String> {
    let commit_ref = format!("{}^{{commit}}", checkpoint.ref_name);
    match checkpoint.storage {
        CheckpointStorage::UserRepository => git_stdout(
            &checkpoint.repo_root,
            &["rev-parse", "--verify", &commit_ref],
            None,
        ),
        CheckpointStorage::Isolated => checkpoint_git_stdout(
            &checkpoint.repo_root,
            &checkpoint_store_path(&checkpoint.repo_root),
            &["rev-parse", "--verify", &commit_ref],
            None,
        ),
    }
}

fn git_repo_root(path: &Path) -> Result<PathBuf, String> {
    let root = git_stdout(path, &["rev-parse", "--show-toplevel"], None)?;
    Ok(PathBuf::from(root))
}

fn checkpoint_store_path(repo_root: &Path) -> PathBuf {
    repo_root
        .join(".burin")
        .join("checkpoints")
        .join(CHECKPOINT_STORE_DIR)
}

fn ensure_checkpoint_store(repo_root: &Path) -> Result<PathBuf, String> {
    let store = crate::burin_dir::ensure_project_burin_subdir(
        repo_root,
        Path::new("checkpoints").join(CHECKPOINT_STORE_DIR),
    )
    .map_err(|error| format!("could not create isolated checkpoint store: {error}"))?;
    let object_format = git_stdout(repo_root, &["rev-parse", "--show-object-format"], None)?;
    if !store.join("HEAD").exists() {
        let object_format_arg = format!("--object-format={object_format}");
        command_stdout(
            crate::project_git::project_git(repo_root)
                .args(["init", "--bare", "--quiet", &object_format_arg])
                .arg(&store),
            "git init --bare checkpoint store",
        )?;
    } else {
        let store_format = checkpoint_git_stdout(
            repo_root,
            &store,
            &["rev-parse", "--show-object-format"],
            None,
        )?;
        if store_format != object_format {
            return Err(format!(
                "checkpoint store uses {store_format} objects but workspace uses {object_format}"
            ));
        }
    }

    let user_objects = user_git_object_directory(repo_root)?;
    let alternates = store.join("objects").join("info").join("alternates");
    let desired = format!("{}\n", user_objects.display());
    if std::fs::read_to_string(&alternates).ok().as_deref() != Some(desired.as_str()) {
        std::fs::write(&alternates, desired).map_err(|error| {
            format!(
                "could not configure checkpoint object alternates {}: {error}",
                alternates.display()
            )
        })?;
    }
    Ok(store)
}

fn user_git_object_directory(repo_root: &Path) -> Result<PathBuf, String> {
    let common_dir = git_stdout(repo_root, &["rev-parse", "--git-common-dir"], None)?;
    let common_dir = {
        let path = PathBuf::from(common_dir);
        if path.is_absolute() {
            path
        } else {
            repo_root.join(path)
        }
    };
    std::fs::canonicalize(common_dir.join("objects")).map_err(|error| {
        format!("could not resolve user Git object directory for checkpoint store: {error}")
    })
}

struct CheckpointLock {
    file: std::fs::File,
}

impl CheckpointLock {
    fn acquire(repo_root: &Path) -> Result<Self, String> {
        let checkpoint_dir =
            crate::burin_dir::ensure_project_burin_subdir(repo_root, "checkpoints")
                .map_err(|error| format!("could not create checkpoint lock directory: {error}"))?;
        let path = checkpoint_dir.join(".lifecycle.lock");
        let file = std::fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(&path)
            .map_err(|error| {
                format!(
                    "could not open checkpoint lifecycle lock {}: {error}",
                    path.display()
                )
            })?;
        file.lock().map_err(|error| {
            format!(
                "could not lock checkpoint lifecycle {}: {error}",
                path.display()
            )
        })?;
        Ok(Self { file })
    }
}

impl Drop for CheckpointLock {
    fn drop(&mut self) {
        let _ = self.file.unlock();
    }
}

fn enforce_retention(repo_root: &Path) -> Result<(), String> {
    enforce_retention_at(
        repo_root,
        epoch_millis(),
        CHECKPOINT_RETENTION_COUNT,
        CHECKPOINT_RETENTION_AGE_MS,
    )
}

fn enforce_retention_at(
    repo_root: &Path,
    now_epoch_ms: u128,
    max_count: usize,
    max_age_ms: u128,
) -> Result<(), String> {
    let metadata_dir = repo_root.join(".burin").join("checkpoints");
    let store = Path::new("checkpoints").join(CHECKPOINT_STORE_DIR);
    if !metadata_dir.exists() || crate::burin_dir::linked_folder(repo_root, store).is_some() {
        return Ok(());
    }

    let mut listed = list_checkpoints_without_retention(repo_root)?;
    let mut store_changed = false;
    for checkpoint in &mut listed.checkpoints {
        if checkpoint.storage == CheckpointStorage::UserRepository {
            migrate_legacy_checkpoint(checkpoint)?;
            store_changed = true;
        }
    }
    delete_user_checkpoint_refs(repo_root)?;
    let valid_refs = listed
        .checkpoints
        .iter()
        .map(|checkpoint| checkpoint.ref_name.as_str())
        .collect::<HashSet<_>>();
    store_changed |= delete_orphan_store_refs(repo_root, &valid_refs)?;
    let valid_migration_packs = listed
        .checkpoints
        .iter()
        .filter_map(|checkpoint| checkpoint.migration_pack.as_deref())
        .collect::<HashSet<_>>();
    store_changed |= release_orphan_migration_packs(repo_root, &valid_migration_packs)?;
    listed.checkpoints.sort_by(|left, right| {
        right
            .created_at_epoch_ms
            .cmp(&left.created_at_epoch_ms)
            .then_with(|| right.id.cmp(&left.id))
    });

    for (index, checkpoint) in listed.checkpoints.iter().enumerate() {
        let expired = now_epoch_ms.saturating_sub(checkpoint.created_at_epoch_ms) > max_age_ms;
        if index < max_count && !expired {
            continue;
        }
        delete_checkpoint(checkpoint)?;
        store_changed = true;
    }

    let store = checkpoint_store_path(repo_root);
    if store_changed && store.join("HEAD").exists() {
        checkpoint_git_stdout(repo_root, &store, &["gc", "--prune=now", "--quiet"], None)?;
    }
    Ok(())
}

fn migrate_legacy_checkpoint(checkpoint: &mut GitCheckpoint) -> Result<(), String> {
    let store = ensure_checkpoint_store(&checkpoint.repo_root)?;
    let migration_pack = copy_checkpoint_objects_to_store(checkpoint, &store)?;
    checkpoint_git_stdout(
        &checkpoint.repo_root,
        &store,
        &[
            "update-ref",
            &checkpoint.ref_name,
            &checkpoint.checkpoint_commit,
        ],
        None,
    )?;

    checkpoint.storage = CheckpointStorage::Isolated;
    checkpoint.migration_pack = Some(migration_pack.clone());
    if let Err(error) = persist_checkpoint_metadata(checkpoint) {
        let _ = checkpoint_git_stdout(
            &checkpoint.repo_root,
            &store,
            &["update-ref", "-d", &checkpoint.ref_name],
            None,
        );
        let _ = release_migration_pack(&store, &migration_pack);
        return Err(error);
    }
    Ok(())
}

fn delete_user_checkpoint_refs(repo_root: &Path) -> Result<(), String> {
    let refs = git_stdout(
        repo_root,
        &[
            "for-each-ref",
            "--format=%(refname)",
            "refs/burin/checkpoints",
        ],
        None,
    )?;
    if refs.is_empty() {
        return Ok(());
    }
    let mut command = crate::project_git::project_git(repo_root);
    command
        .args(["update-ref", "--stdin"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = command
        .spawn()
        .map_err(|error| format!("failed to delete legacy checkpoint refs: {error}"))?;
    let mut stdin = child
        .stdin
        .take()
        .ok_or_else(|| "could not write legacy checkpoint ref deletion batch".to_string())?;
    for ref_name in refs.lines() {
        writeln!(stdin, "delete {ref_name}")
            .map_err(|error| format!("could not delete legacy checkpoint refs: {error}"))?;
    }
    drop(stdin);
    let output = child
        .wait_with_output()
        .map_err(|error| format!("could not delete legacy checkpoint refs: {error}"))?;
    if !output.status.success() {
        return Err(command_failure(
            "git update-ref legacy checkpoint deletion",
            &output,
        ));
    }
    Ok(())
}

fn delete_orphan_store_refs(repo_root: &Path, valid_refs: &HashSet<&str>) -> Result<bool, String> {
    let store = checkpoint_store_path(repo_root);
    if !store.join("HEAD").exists() {
        return Ok(false);
    }
    let refs = checkpoint_git_stdout(
        repo_root,
        &store,
        &[
            "for-each-ref",
            "--format=%(refname)",
            "refs/burin/checkpoints",
        ],
        None,
    )?;
    let orphan_refs = refs
        .lines()
        .filter(|ref_name| !valid_refs.contains(*ref_name))
        .collect::<Vec<_>>();
    if orphan_refs.is_empty() {
        return Ok(false);
    }

    let mut command = crate::project_git::project_git(repo_root);
    command
        .arg("--git-dir")
        .arg(&store)
        .args(["update-ref", "--stdin"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = command
        .spawn()
        .map_err(|error| format!("failed to delete orphan checkpoint refs: {error}"))?;
    let mut stdin = child
        .stdin
        .take()
        .ok_or_else(|| "could not write orphan checkpoint ref deletion batch".to_string())?;
    for ref_name in orphan_refs {
        writeln!(stdin, "delete {ref_name}")
            .map_err(|error| format!("could not delete orphan checkpoint refs: {error}"))?;
    }
    drop(stdin);
    let output = child
        .wait_with_output()
        .map_err(|error| format!("could not delete orphan checkpoint refs: {error}"))?;
    if !output.status.success() {
        return Err(command_failure(
            "git update-ref orphan checkpoint deletion",
            &output,
        ));
    }
    Ok(true)
}

fn release_orphan_migration_packs(
    repo_root: &Path,
    valid_pack_hashes: &HashSet<&str>,
) -> Result<bool, String> {
    let pack_dir = checkpoint_store_path(repo_root)
        .join("objects")
        .join("pack");
    if !pack_dir.exists() {
        return Ok(false);
    }
    let mut changed = false;
    for entry in std::fs::read_dir(&pack_dir)
        .map_err(|error| format!("could not inspect migrated checkpoint packs: {error}"))?
    {
        let entry = entry
            .map_err(|error| format!("could not inspect migrated checkpoint packs: {error}"))?;
        let path = entry.path();
        let Some(file_name) = path.file_name().and_then(|name| name.to_str()) else {
            continue;
        };
        let Some(pack_hash) = file_name
            .strip_prefix("pack-")
            .and_then(|name| name.strip_suffix(".keep"))
        else {
            continue;
        };
        if valid_pack_hashes.contains(pack_hash) {
            continue;
        }
        let marker = std::fs::read_to_string(&path).unwrap_or_default();
        if !marker.contains("burin-checkpoint-migration") {
            continue;
        }
        std::fs::remove_file(&path).map_err(|error| {
            format!(
                "could not release orphan migrated checkpoint pack {}: {error}",
                path.display()
            )
        })?;
        changed = true;
    }
    Ok(changed)
}

fn copy_checkpoint_objects_to_store(
    checkpoint: &GitCheckpoint,
    store: &Path,
) -> Result<String, String> {
    let mut pack = crate::project_git::project_git(&checkpoint.repo_root)
        .args(["pack-objects", "--revs", "--stdout"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|error| format!("failed to start Git checkpoint migration pack: {error}"))?;
    let pack_stdout = pack
        .stdout
        .take()
        .ok_or_else(|| "could not read Git checkpoint migration pack".to_string())?;
    let index = crate::project_git::project_git(&checkpoint.repo_root)
        .arg("--git-dir")
        .arg(store)
        .args(["index-pack", "--keep=burin-checkpoint-migration", "--stdin"])
        .stdin(Stdio::from(pack_stdout))
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|error| format!("failed to start Git checkpoint migration index: {error}"))?;
    let mut pack_stdin = pack
        .stdin
        .take()
        .ok_or_else(|| "could not seed Git checkpoint migration pack".to_string())?;
    writeln!(pack_stdin, "{}", checkpoint.checkpoint_commit)
        .and_then(|_| writeln!(pack_stdin, "^{}", checkpoint.base_head))
        .map_err(|error| format!("could not seed Git checkpoint migration pack: {error}"))?;
    drop(pack_stdin);

    let pack_output = pack
        .wait_with_output()
        .map_err(|error| format!("could not finish Git checkpoint migration pack: {error}"))?;
    let index_output = index
        .wait_with_output()
        .map_err(|error| format!("could not finish Git checkpoint migration index: {error}"))?;
    if !pack_output.status.success() {
        return Err(command_failure(
            "git pack-objects checkpoint migration",
            &pack_output,
        ));
    }
    if !index_output.status.success() {
        return Err(command_failure(
            "git index-pack checkpoint migration",
            &index_output,
        ));
    }
    let pack_hash = String::from_utf8_lossy(&index_output.stdout)
        .split_whitespace()
        .last()
        .unwrap_or_default()
        .trim()
        .to_string();
    if !matches!(pack_hash.len(), 40 | 64)
        || !pack_hash
            .chars()
            .all(|character| character.is_ascii_hexdigit())
    {
        return Err("git index-pack checkpoint migration returned no pack hash".to_string());
    }
    Ok(pack_hash)
}

fn delete_checkpoint(checkpoint: &GitCheckpoint) -> Result<(), String> {
    match checkpoint.storage {
        CheckpointStorage::UserRepository => {
            git_stdout(
                &checkpoint.repo_root,
                &["update-ref", "-d", &checkpoint.ref_name],
                None,
            )?;
        }
        CheckpointStorage::Isolated => {
            let store = checkpoint_store_path(&checkpoint.repo_root);
            checkpoint_git_stdout(
                &checkpoint.repo_root,
                &store,
                &["update-ref", "-d", &checkpoint.ref_name],
                None,
            )?;
            if let Some(pack_hash) = &checkpoint.migration_pack {
                release_migration_pack(&store, pack_hash)?;
            }
        }
    }
    std::fs::remove_file(&checkpoint.metadata_path).map_err(|error| {
        format!(
            "could not remove expired checkpoint metadata {}: {error}",
            checkpoint.metadata_path.display()
        )
    })
}

fn release_migration_pack(store: &Path, pack_hash: &str) -> Result<(), String> {
    let keep = store
        .join("objects")
        .join("pack")
        .join(format!("pack-{pack_hash}.keep"));
    match std::fs::remove_file(&keep) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(format!(
            "could not release migrated checkpoint pack {}: {error}",
            keep.display()
        )),
    }
}

fn directory_size(path: &Path) -> Result<u64, String> {
    let mut size = 0_u64;
    let entries = std::fs::read_dir(path)
        .map_err(|error| format!("could not inspect checkpoint storage: {error}"))?;
    for entry in entries {
        let entry =
            entry.map_err(|error| format!("could not inspect checkpoint storage: {error}"))?;
        let file_type = entry
            .file_type()
            .map_err(|error| format!("could not inspect checkpoint storage: {error}"))?;
        if file_type.is_dir() {
            size = size.saturating_add(directory_size(&entry.path())?);
        } else if file_type.is_file() {
            size = size.saturating_add(
                entry
                    .metadata()
                    .map_err(|error| format!("could not inspect checkpoint storage: {error}"))?
                    .len(),
            );
        }
    }
    Ok(size)
}

fn git_stdout(root: &Path, args: &[&str], index: Option<&Path>) -> Result<String, String> {
    git_stdout_with_env(root, args, index, &[])
}

fn checkpoint_git_stdout(
    root: &Path,
    store: &Path,
    args: &[&str],
    index: Option<&Path>,
) -> Result<String, String> {
    checkpoint_git_stdout_with_env(root, store, args, index, &[])
}

fn checkpoint_snapshot_git_stdout(
    root: &Path,
    store: &Path,
    args: &[&str],
    index: Option<&Path>,
) -> Result<String, String> {
    checkpoint_snapshot_git_stdout_with_env(root, store, args, index, &[])
}

fn checkpoint_snapshot_git_stdout_with_checkpoint_identity(
    root: &Path,
    store: &Path,
    args: &[&str],
    index: Option<&Path>,
) -> Result<String, String> {
    checkpoint_snapshot_git_stdout_with_env(
        root,
        store,
        args,
        index,
        &[
            ("GIT_AUTHOR_NAME", "Burin Checkpoint"),
            ("GIT_AUTHOR_EMAIL", "checkpoint@burin.local"),
            ("GIT_COMMITTER_NAME", "Burin Checkpoint"),
            ("GIT_COMMITTER_EMAIL", "checkpoint@burin.local"),
        ],
    )
}

fn checkpoint_snapshot_git_stdout_with_env(
    root: &Path,
    store: &Path,
    args: &[&str],
    index: Option<&Path>,
    env: &[(&str, &str)],
) -> Result<String, String> {
    let user_objects = user_git_object_directory(root)?;
    let mut command = crate::project_git::project_git(root);
    command
        .args(content_filter_bypass_args(root))
        .args(args)
        .env("GIT_OBJECT_DIRECTORY", store.join("objects"))
        .env("GIT_ALTERNATE_OBJECT_DIRECTORIES", user_objects);
    if let Some(index) = index {
        command.env("GIT_INDEX_FILE", index);
    }
    for (key, value) in env {
        command.env(key, value);
    }
    command_stdout(&mut command, &format!("git {}", args.join(" ")))
}

/// Config overrides that make Git read and write working-tree bytes verbatim.
///
/// A checkpoint has to be a self-contained snapshot of what the working tree
/// holds, stored where Burin controls its lifetime. A content filter breaks
/// both halves of that. git-lfs's `clean` filter replaces a file's bytes with a
/// short pointer and parks the real content in the user's `.git/lfs/objects` —
/// a store Burin does not own, does not write to, and cannot protect. The
/// checkpoint then records a pointer whose referent `git lfs prune` is entitled
/// to delete, because nothing LFS can see references it: checkpoint refs live
/// in the isolated store. Reverting through a `smudge` filter that cannot
/// resolve the pointer does not fail harmlessly either — Git removes the path
/// and exits non-zero, so the revert destroys the file it was asked to rescue
/// and the copy it meant to rescue it from (#4286).
///
/// Bypassing the filters stores the bytes themselves in the isolated store,
/// where retention is the only thing that can remove them, and writes those
/// same bytes back on revert. Both sides of the checkpoint/current comparison
/// run through here, so the diff stays consistent; a filter that is not
/// configured produces no arguments, leaving repositories without filters
/// running exactly the commands they ran before.
fn content_filter_bypass_args(repo_root: &Path) -> Vec<String> {
    // `clean`/`smudge` are the byte-level pair; `process` is the long-running
    // form that supersedes them, so leaving it set would keep the filter alive.
    // `required` must go too: an empty command for a required filter is an
    // error rather than a passthrough.
    const SETTINGS: [&str; 4] = ["clean", "smudge", "process", "required"];
    let Ok(configured) = git_stdout(repo_root, &["config", "--get-regexp", "^filter\\."], None)
    else {
        // No filters configured, or no readable config: nothing to bypass.
        return Vec::new();
    };
    let mut drivers: Vec<&str> = configured
        .lines()
        .filter_map(|line| line.split_whitespace().next())
        .filter_map(|key| key.strip_prefix("filter."))
        // A driver name may itself contain dots, so trim from the right.
        .filter_map(|key| key.rsplit_once('.'))
        .filter(|(_, setting)| SETTINGS.contains(setting))
        .map(|(driver, _)| driver)
        .collect();
    drivers.sort_unstable();
    drivers.dedup();
    drivers
        .into_iter()
        .flat_map(|driver| {
            [
                // `cat` is the identity filter. An empty `clean`/`smudge` would
                // also disable it, but `cat` keeps the pipeline shape Git
                // expects for filters declared by a `.gitattributes` the
                // checkpoint does not control.
                format!("filter.{driver}.clean=cat"),
                format!("filter.{driver}.smudge=cat"),
                format!("filter.{driver}.process="),
                format!("filter.{driver}.required=false"),
            ]
        })
        .flat_map(|assignment| ["-c".to_string(), assignment])
        .collect()
}

fn checkpoint_git_stdout_with_env(
    root: &Path,
    store: &Path,
    args: &[&str],
    index: Option<&Path>,
    env: &[(&str, &str)],
) -> Result<String, String> {
    let mut command = crate::project_git::project_git(root);
    command
        .arg("--git-dir")
        .arg(store)
        .arg("--work-tree")
        .arg(root)
        .args(args);
    if let Some(index) = index {
        command.env("GIT_INDEX_FILE", index);
    }
    for (key, value) in env {
        command.env(key, value);
    }
    command_stdout(&mut command, &format!("git {}", args.join(" ")))
}

fn checkpoint_object_stdout(checkpoint: &GitCheckpoint, args: &[&str]) -> Result<String, String> {
    match checkpoint.storage {
        CheckpointStorage::UserRepository => git_stdout(&checkpoint.repo_root, args, None),
        CheckpointStorage::Isolated => checkpoint_git_stdout(
            &checkpoint.repo_root,
            &checkpoint_store_path(&checkpoint.repo_root),
            args,
            None,
        ),
    }
}

/// Run a snapshot-scoped Git command and keep its output as raw bytes, for
/// machine-readable `-z` formats whose records are not text.
fn checkpoint_snapshot_git_bytes(
    root: &Path,
    store: &Path,
    args: &[&str],
    index: Option<&Path>,
) -> Result<Vec<u8>, String> {
    let user_objects = user_git_object_directory(root)?;
    let label = format!("git {}", args.join(" "));
    let mut command = crate::project_git::project_git(root);
    command
        .args(content_filter_bypass_args(root))
        .args(args)
        .env("GIT_OBJECT_DIRECTORY", store.join("objects"))
        .env("GIT_ALTERNATE_OBJECT_DIRECTORIES", user_objects);
    if let Some(index) = index {
        command.env("GIT_INDEX_FILE", index);
    }
    let output = command
        .output()
        .map_err(|error| format!("failed to run {label}: {error}"))?;
    if !output.status.success() {
        return Err(command_failure(&label, &output));
    }
    Ok(output.stdout)
}

/// Run a Git command against the user's working tree with checkpoint objects
/// readable, passing the path set on stdin so a large revert cannot overflow
/// the command line and so no path is reinterpreted as pathspec magic.
fn user_git_with_checkpoint_objects_pathspec(
    checkpoint: &GitCheckpoint,
    root: &Path,
    args: &[&str],
    paths: &[String],
) -> Result<String, String> {
    let label = format!("git {}", args.join(" "));
    let mut command = crate::project_git::project_git(root);
    command
        .args(content_filter_bypass_args(root))
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    if checkpoint.storage == CheckpointStorage::Isolated {
        command.env(
            "GIT_ALTERNATE_OBJECT_DIRECTORIES",
            checkpoint_store_path(root).join("objects"),
        );
    }
    let mut child = command
        .spawn()
        .map_err(|error| format!("failed to run {label}: {error}"))?;
    let mut stdin = child
        .stdin
        .take()
        .ok_or_else(|| format!("could not open stdin for {label}"))?;
    let written = paths.iter().try_for_each(|path| {
        stdin
            .write_all(format!(":(literal){path}").as_bytes())
            .and_then(|()| stdin.write_all(&[0]))
    });
    drop(stdin);
    let output = child
        .wait_with_output()
        .map_err(|error| format!("failed to run {label}: {error}"))?;
    written.map_err(|error| format!("could not send paths to {label}: {error}"))?;
    if !output.status.success() {
        return Err(command_failure(&label, &output));
    }
    Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
}

fn git_stdout_with_env(
    root: &Path,
    args: &[&str],
    index: Option<&Path>,
    env: &[(&str, &str)],
) -> Result<String, String> {
    let mut command = crate::project_git::project_git(root);
    command.args(args);
    if let Some(index) = index {
        command.env("GIT_INDEX_FILE", index);
    }
    for (key, value) in env {
        command.env(key, value);
    }
    command_stdout(&mut command, &format!("git {}", args.join(" ")))
}

fn command_stdout(command: &mut Command, label: &str) -> Result<String, String> {
    let output = command
        .output()
        .map_err(|error| format!("failed to run {label}: {error}"))?;
    if !output.status.success() {
        return Err(command_failure(label, &output));
    }
    Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
}

fn command_failure(label: &str, output: &std::process::Output) -> String {
    let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
    let stdout = String::from_utf8_lossy(&output.stdout).trim().to_string();
    let detail = if stderr.is_empty() { stdout } else { stderr };
    format!("{label} failed: {detail}")
}

struct TempIndex {
    path: PathBuf,
}

impl TempIndex {
    /// `id` names the index for a human reading the temp directory; it does not
    /// make the path unique.
    ///
    /// Git takes an exclusive `.lock` beside the index, so two holders of the
    /// same path fail with "unable to write new index file" — the loser's
    /// verdict then depends on what else was running. The checkpoint ids used
    /// in the product already carry a pid, but a caller that passes a fixed id
    /// (as a test did) collides with every concurrent copy of itself. Owning
    /// the uniqueness here means no caller has to remember it.
    fn new(id: &str) -> Self {
        static INDEX_COUNTER: AtomicU64 = AtomicU64::new(0);

        let unique = INDEX_COUNTER.fetch_add(1, Ordering::Relaxed);
        let process = std::process::id();
        Self {
            path: std::env::temp_dir()
                .join(format!("burin-checkpoint-{id}-{process}-{unique}.index")),
        }
    }

    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempIndex {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
        let mut lock_path = self.path.as_os_str().to_os_string();
        lock_path.push(".lock");
        let _ = std::fs::remove_file(PathBuf::from(lock_path));
    }
}

fn epoch_millis() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
}

fn next_checkpoint_id(now: u128) -> String {
    let counter = CHECKPOINT_COUNTER.fetch_add(1, Ordering::Relaxed);
    format!("{now}-{}-{counter}", std::process::id())
}

fn sanitize_checkpoint_id(raw: &str) -> Result<String, String> {
    let id = raw.trim();
    if id.is_empty()
        || id.contains('/')
        || id.contains('\\')
        || id.contains("..")
        || id.chars().any(char::is_whitespace)
    {
        return Err("checkpoint id must be a single metadata id, not a path".to_string());
    }
    Ok(id.to_string())
}

mod revert;
mod snapshot;

#[cfg(test)]
mod tests;
