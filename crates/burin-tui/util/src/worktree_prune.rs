//! `/worktree-prune` — list git worktrees with reclaim status and safely prune
//! the disposable ones.
//!
//! This is the TUI's self-maintenance pillar: a long-lived dogfooding machine
//! accretes dozens of agent/codex/eval worktrees, each carrying a multi-GB
//! `target/`, `.build/`, and `.harn/` cache. Reclaiming them by hand is exactly
//! the kind of disk hygiene the workbench should do for the user. This command
//! encodes the same hard guards a careful manual sweep uses so it can never
//! delete live or unsalvaged work.
//!
//! # Layering note (v1)
//!
//! Per AGENTS.md, deterministic local git facts ideally live in `harn-hostlib`
//! / pipelines. There is no Harn capability for git-worktree facts yet, so v1
//! shells `git worktree list --porcelain` + `git status` + `git branch
//! --merged` directly from the TUI. The pure classification core
//! ([`classify`]) is git-free and the I/O is isolated in [`gather_worktrees`],
//! so promoting the fact-gathering into a Harn `hostlib_worktree_*` capability
//! later is a drop-in swap. Tracked as a follow-up.
//!
//! # Safety model
//!
//! [`classify`] is the single source of truth for what is reclaimable. A
//! worktree is reclaimable **only** when ALL of these hold:
//!
//! * it is not the main checkout (never remove the repo you're standing in),
//! * it is not the worktree the command is running from,
//! * no process has its cwd inside it (`lsof`-derived `has_process`),
//! * it has no uncommitted/untracked real edits (build artifacts don't count),
//! * it has no unpushed commits (would lose work),
//! * its branch is merged into the upstream default branch OR the branch is
//!   gone/detached (abandoned),
//! * it is older than the age floor (default 60 min) so an in-flight agent
//!   loop that just created its worktree is never swept.
//!
//! Anything failing a guard is reported with the reason and skipped. The
//! default is a dry-run preview; `--apply` is required to actually remove.

use crate::project_git::{project_git, project_git_change};
use crate::workspace_trust::allows_project_programs;
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use crate::environment_profile_artifacts::parse_environment_profile;

/// Default age floor: a worktree younger than this is presumed active and is
/// never swept, even if it looks clean and merged. Matches the ~60-minute
/// manual-sweep convention.
pub const DEFAULT_MIN_AGE: Duration = Duration::from_secs(60 * 60);

/// One git worktree plus the facts the guard logic needs. Construct directly in
/// tests to exercise [`classify`] without touching git or the filesystem.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorktreeEntry {
    /// Absolute path of the worktree root.
    pub path: PathBuf,
    /// Branch name (without `refs/heads/`), or `None` for a detached HEAD.
    pub branch: Option<String>,
    /// `true` for the repository's main checkout (the non-linked worktree).
    pub is_main: bool,
    /// `true` if this is the worktree the command itself is running from.
    pub is_current: bool,
    /// `true` if a running process has its working directory inside this tree.
    pub has_process: bool,
    /// `true` if there are uncommitted or untracked *real* edits (build
    /// artifacts already filtered out by the gatherer).
    pub dirty: bool,
    /// `true` if the branch has commits not present on its upstream / the
    /// default branch (work that would be lost).
    pub unpushed: bool,
    /// `true` if the branch is merged into the default branch.
    pub merged: bool,
    /// `true` if the branch no longer exists (deleted) or HEAD is detached —
    /// an abandoned worktree.
    pub abandoned: bool,
    /// Age of the worktree (now - newest mtime under the tree).
    pub age: Duration,
    /// On-disk size in bytes.
    pub size_bytes: u64,
}

/// Why a worktree was kept (not reclaimable). Ordered roughly by severity so a
/// single most-important reason can be surfaced.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProtectReason {
    /// The repository's main checkout — never removable.
    MainCheckout,
    /// The worktree the command is running from.
    CurrentWorktree,
    /// A process is using it (another session / codex / agent loop).
    InUse,
    /// Has uncommitted or untracked real edits — salvage before removing.
    Dirty,
    /// Has commits not yet pushed/merged — would lose work.
    Unpushed,
    /// Branch is neither merged nor abandoned — still live work.
    NotMerged,
    /// Younger than the age floor — presumed active.
    TooYoung,
}

impl ProtectReason {
    #[must_use]
    pub fn label(self) -> &'static str {
        match self {
            ProtectReason::MainCheckout => "main checkout",
            ProtectReason::CurrentWorktree => "current worktree",
            ProtectReason::InUse => "in use (process attached)",
            ProtectReason::Dirty => "dirty (uncommitted edits)",
            ProtectReason::Unpushed => "unpushed commits",
            ProtectReason::NotMerged => "branch not merged",
            ProtectReason::TooYoung => "too recent",
        }
    }
}

/// The outcome of classifying one worktree.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Classification {
    /// Safe to remove and reclaim its disk.
    Reclaimable,
    /// Kept, with the first failing guard.
    Protected(ProtectReason),
}

impl Classification {
    #[must_use]
    pub fn is_reclaimable(self) -> bool {
        matches!(self, Classification::Reclaimable)
    }
}

/// The pure guard core. Returns [`Classification::Reclaimable`] only when every
/// hard guard passes; otherwise the first (most important) failing reason.
///
/// Guard order is deliberate: structural protections (main / current / in-use)
/// come first, then unsalvaged-work protections (dirty / unpushed), then the
/// "is this actually abandoned" check (merged-or-abandoned), then the age floor.
#[must_use]
pub fn classify(entry: &WorktreeEntry, min_age: Duration) -> Classification {
    if entry.is_main {
        return Classification::Protected(ProtectReason::MainCheckout);
    }
    if entry.is_current {
        return Classification::Protected(ProtectReason::CurrentWorktree);
    }
    if entry.has_process {
        return Classification::Protected(ProtectReason::InUse);
    }
    if entry.dirty {
        return Classification::Protected(ProtectReason::Dirty);
    }
    if entry.unpushed {
        return Classification::Protected(ProtectReason::Unpushed);
    }
    // Only sweep worktrees whose work is accounted for: either the branch is
    // merged into the default branch, or it is abandoned (deleted/detached).
    if !entry.merged && !entry.abandoned {
        return Classification::Protected(ProtectReason::NotMerged);
    }
    if entry.age < min_age {
        return Classification::Protected(ProtectReason::TooYoung);
    }
    Classification::Reclaimable
}

/// A classified worktree (entry + verdict), for reporting.
#[derive(Debug, Clone)]
pub struct ClassifiedWorktree {
    pub entry: WorktreeEntry,
    pub verdict: Classification,
}

/// Options parsed from the slash-command args.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PruneOptions {
    /// Actually remove reclaimable worktrees. Default `false` (dry-run).
    pub apply: bool,
    /// Age floor below which a worktree is never swept.
    pub min_age: Duration,
}

impl Default for PruneOptions {
    fn default() -> Self {
        PruneOptions {
            apply: false,
            min_age: DEFAULT_MIN_AGE,
        }
    }
}

/// Parse `/worktree-prune [--apply] [--min-age <minutes>]` args.
///
/// # Errors
/// Returns an error message for an unknown flag or a malformed `--min-age`.
pub fn parse_options(args: &[String]) -> Result<PruneOptions, String> {
    let mut opts = PruneOptions::default();
    let mut iter = args.iter();
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "--apply" | "apply" => opts.apply = true,
            "--dry-run" | "--preview" => opts.apply = false,
            "--min-age" => {
                let minutes = iter
                    .next()
                    .ok_or_else(|| "--min-age requires a value in minutes".to_string())?;
                let parsed: u64 = minutes
                    .parse()
                    .map_err(|_| format!("invalid --min-age value: {minutes}"))?;
                opts.min_age = Duration::from_secs(parsed * 60);
            }
            other if other.starts_with("--min-age=") => {
                let value = &other["--min-age=".len()..];
                let parsed: u64 = value
                    .parse()
                    .map_err(|_| format!("invalid --min-age value: {value}"))?;
                opts.min_age = Duration::from_secs(parsed * 60);
            }
            other => {
                return Err(format!(
                    "Unknown /worktree-prune option: {other}. Usage: /worktree-prune [--apply] [--min-age <minutes>]"
                ))
            }
        }
    }
    Ok(opts)
}

/// Drive the `/worktree-prune` command end to end: gather worktree facts,
/// classify, optionally remove reclaimable ones, and render a notice.
///
/// # Errors
/// Returns an error if `git` is unavailable or the repo cannot be inspected.
pub fn run_worktree_prune_command(project_root: &Path, args: &[String]) -> Result<String, String> {
    let opts = parse_options(args)?;
    let classified = gather_worktrees(project_root, opts.min_age)?;
    if opts.apply {
        let removed = apply_prune(project_root, &classified);
        Ok(render_report(&classified, opts, Some(&removed)))
    } else {
        Ok(render_report(&classified, opts, None))
    }
}

/// Outcome of attempting to remove the reclaimable worktrees.
#[derive(Debug, Default)]
pub struct PruneOutcome {
    /// (path, reclaimed bytes) for each successfully removed worktree.
    pub removed: Vec<(PathBuf, u64)>,
    /// (path, error) for worktrees we tried to remove but git refused.
    pub failed: Vec<(PathBuf, String)>,
}

impl PruneOutcome {
    #[must_use]
    pub fn reclaimed_bytes(&self) -> u64 {
        self.removed.iter().map(|(_, bytes)| bytes).sum()
    }
}

/// Remove every reclaimable worktree via `git worktree remove` and prune stale
/// registrations afterward. Protected worktrees are never touched.
fn apply_prune(project_root: &Path, classified: &[ClassifiedWorktree]) -> PruneOutcome {
    let mut outcome = PruneOutcome::default();
    for item in classified {
        if !item.verdict.is_reclaimable() {
            continue;
        }
        let path = &item.entry.path;
        match remove_worktree(project_root, path) {
            Ok(()) => {
                outcome.removed.push((path.clone(), item.entry.size_bytes));
            }
            Err(first_error) => {
                let cleanup_failures = cleanup_disposable_artifacts(path);
                match remove_worktree(project_root, path) {
                    Ok(()) => {
                        outcome.removed.push((path.clone(), item.entry.size_bytes));
                    }
                    Err(second_error) => {
                        let cleanup_note = render_cleanup_failures(&cleanup_failures);
                        outcome.failed.push((
                            path.clone(),
                            format!("{second_error}{cleanup_note} (initial error: {first_error})"),
                        ));
                    }
                }
            }
        }
    }
    // Clean up any registrations git left dangling.
    if let Ok(mut command) = project_git_change(project_root) {
        let _ = command.args(["worktree", "prune"]).output();
    }
    outcome
}

fn remove_worktree(project_root: &Path, path: &Path) -> Result<(), String> {
    let output = project_git_change(project_root)?
        .arg("worktree")
        .arg("remove")
        .arg(path)
        .output()
        .map_err(|error| error.to_string())?;
    if output.status.success() {
        Ok(())
    } else {
        let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
        if stderr.is_empty() {
            Err(format!("git worktree remove exited with {}", output.status))
        } else {
            Err(stderr)
        }
    }
}

fn render_cleanup_failures(failures: &[(PathBuf, String)]) -> String {
    if failures.is_empty() {
        return String::new();
    }
    let summary = failures
        .iter()
        .take(3)
        .map(|(path, error)| format!("{}: {error}", path.display()))
        .collect::<Vec<_>>()
        .join("; ");
    let suffix = if failures.len() > 3 {
        format!("; +{} more", failures.len() - 3)
    } else {
        String::new()
    };
    format!("; cleanup failed for {summary}{suffix}")
}

/// Gather and classify every worktree of the repo at `project_root`.
///
/// # Errors
/// Returns an error if `git worktree list` fails.
pub fn gather_worktrees(
    project_root: &Path,
    min_age: Duration,
) -> Result<Vec<ClassifiedWorktree>, String> {
    let entries = list_worktrees(project_root, min_age)?;
    Ok(entries
        .into_iter()
        .map(|entry| {
            let verdict = classify(&entry, min_age);
            ClassifiedWorktree { entry, verdict }
        })
        .collect())
}

/// Parse `git worktree list --porcelain` and enrich each entry with status,
/// merge, size, age, and process facts.
fn list_worktrees(project_root: &Path, _min_age: Duration) -> Result<Vec<WorktreeEntry>, String> {
    let output = project_git(project_root)
        .args(["worktree", "list", "--porcelain"])
        .output()
        .map_err(|error| format!("failed to run git worktree list: {error}"))?;
    if !output.status.success() {
        return Err(format!(
            "git worktree list failed: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    let records = parse_porcelain(&stdout);
    let merged = merged_branches(project_root);
    let current = current_worktree_path();
    let busy_paths = process_busy_paths();

    let mut entries = Vec::new();
    for (index, record) in records.iter().enumerate() {
        let path = PathBuf::from(&record.path);
        let is_main = index == 0;
        let is_current = current.as_ref().is_some_and(|cur| paths_equal(cur, &path));
        let has_process = busy_paths.iter().any(|busy| path_within(busy, &path));
        let dirty = !is_main && worktree_dirty(&path);
        let branch = record.branch.clone();
        let abandoned = branch.is_none();
        let is_merged = branch.as_ref().is_some_and(|b| merged.contains(b));
        let unpushed = branch
            .as_ref()
            .is_some_and(|b| branch_has_unpushed(project_root, b));
        let age = worktree_age(&path);
        let size_bytes = dir_size(&path);
        entries.push(WorktreeEntry {
            path,
            branch,
            is_main,
            is_current,
            has_process,
            dirty,
            unpushed,
            merged: is_merged,
            abandoned,
            age,
            size_bytes,
        });
    }
    Ok(entries)
}

/// A single porcelain worktree record.
struct PorcelainRecord {
    path: String,
    branch: Option<String>,
}

/// Parse the porcelain stream into per-worktree records. Pure (string in,
/// records out) so it is unit-testable without git.
fn parse_porcelain(stdout: &str) -> Vec<PorcelainRecord> {
    let mut records = Vec::new();
    let mut path: Option<String> = None;
    let mut branch: Option<String> = None;
    let mut detached = false;
    for line in stdout.lines() {
        if let Some(rest) = line.strip_prefix("worktree ") {
            // Flush the previous record at the start of a new one.
            if let Some(p) = path.take() {
                records.push(PorcelainRecord {
                    path: p,
                    branch: if detached { None } else { branch.take() },
                });
            }
            path = Some(rest.to_string());
            branch = None;
            detached = false;
        } else if let Some(rest) = line.strip_prefix("branch ") {
            branch = Some(rest.trim_start_matches("refs/heads/").to_string());
        } else if line == "detached" {
            detached = true;
        }
    }
    if let Some(p) = path {
        records.push(PorcelainRecord {
            path: p,
            branch: if detached { None } else { branch },
        });
    }
    records
}

/// Set of branch names merged into the upstream default branch. Tries
/// `origin/main`, then `origin/master`, then local `main`/`master`.
fn merged_branches(project_root: &Path) -> HashSet<String> {
    for base in ["origin/main", "origin/master", "main", "master"] {
        let output = project_git(project_root)
            .args(["branch", "--format=%(refname:short)", "--merged", base])
            .output();
        if let Ok(out) = output {
            if out.status.success() {
                let stdout = String::from_utf8_lossy(&out.stdout);
                let set: HashSet<String> = stdout
                    .lines()
                    .map(|line| line.trim().to_string())
                    .filter(|line| !line.is_empty())
                    .collect();
                if !set.is_empty() {
                    return set;
                }
            }
        }
    }
    HashSet::new()
}

/// `true` if the branch has commits not contained in the default branch (work
/// that a prune would lose). Conservative: any error counts as "unpushed" so we
/// never delete on uncertainty.
fn branch_has_unpushed(project_root: &Path, branch: &str) -> bool {
    for base in ["origin/main", "origin/master"] {
        let output = project_git(project_root)
            .args(["rev-list", "--count", &format!("{base}..{branch}")])
            .output();
        if let Ok(out) = output {
            if out.status.success() {
                let count = String::from_utf8_lossy(&out.stdout).trim().to_string();
                return count.parse::<u64>().map(|n| n > 0).unwrap_or(true);
            }
        }
    }
    // Could not establish a baseline — treat as unpushed (protect).
    true
}

/// `true` if the worktree has real uncommitted/untracked edits. Build-artifact
/// and tooling noise (`target/`, `.build/`, `.harn/`, `node_modules/`, etc.) is
/// ignored so a tree whose only "change" is a regenerated cache is disposable.
fn worktree_dirty(path: &Path) -> bool {
    // Without trust the status below leaves nested repositories out.
    if path.join(".gitmodules").exists() && !allows_project_programs(path) {
        return true;
    }
    let disposable_paths = disposable_paths_for_worktree(path);
    let output = project_git(path)
        .args(["status", "--porcelain", "--untracked-files=normal"])
        .output();
    let Ok(out) = output else {
        // Cannot determine — treat as dirty (protect).
        return true;
    };
    if !out.status.success() {
        return true;
    }
    let stdout = String::from_utf8_lossy(&out.stdout);
    status_has_real_edits_with_paths(&stdout, &disposable_paths)
}

/// Baseline disposable path prefixes — uncommitted entries entirely under
/// these are build artifacts / tooling output, not work to salvage. Project
/// profiles can add stack-specific paths such as nested `frontend/node_modules`
/// or `ios/Pods`.
const DEFAULT_DISPOSABLE_PREFIXES: &[&str] = &[
    "target/",
    ".target/",
    ".build/",
    ".harn/",
    "node_modules/",
    "Pods/",
    ".venv/",
    "venv/",
    "__pycache__/",
    ".codex/",
    ".burin/",
    ".DS_Store",
];

/// Pure: given `git status --porcelain` output, decide whether any change is a
/// real (non-build-artifact) edit. Unit-testable without git.
#[must_use]
pub fn status_has_real_edits(porcelain: &str) -> bool {
    let disposable_paths = default_disposable_paths();
    status_has_real_edits_with_paths(porcelain, &disposable_paths)
}

#[must_use]
fn status_has_real_edits_with_paths(porcelain: &str, disposable_paths: &[String]) -> bool {
    for line in porcelain.lines() {
        if line.len() < 3 {
            continue;
        }
        // Porcelain v1: XY<space>path. Strip the 2-char status + separator.
        let path = line[3..].trim();
        // Renames render as "old -> new"; check the destination.
        let path = path.rsplit(" -> ").next().unwrap_or(path);
        let disposable = disposable_paths
            .iter()
            .any(|prefix| status_path_matches_prefix(path, prefix));
        if !disposable {
            return true;
        }
    }
    false
}

fn cleanup_disposable_artifacts(worktree_path: &Path) -> Vec<(PathBuf, String)> {
    let mut failures = Vec::new();
    for relative_path in disposable_paths_for_worktree(worktree_path) {
        let target = worktree_path.join(&relative_path);
        // A link as the last name is removed itself, below. One on the way
        // would have the removal happen wherever it leads.
        let link = target
            .ancestors()
            .skip(1)
            .take_while(|parent| *parent != worktree_path)
            .filter(|parent| {
                std::fs::symlink_metadata(parent)
                    .is_ok_and(|metadata| metadata.file_type().is_symlink())
            })
            .last();
        if let Some(link) = link {
            failures.push((
                target.clone(),
                localized_format!(
                    "{} is a link; replace it with a real folder",
                    link.display()
                ),
            ));
            continue;
        }
        let metadata = match std::fs::symlink_metadata(&target) {
            Ok(metadata) => metadata,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
            Err(error) => {
                failures.push((target, error.to_string()));
                continue;
            }
        };
        let remove_result = if metadata.file_type().is_symlink() || metadata.is_file() {
            std::fs::remove_file(&target)
        } else if metadata.is_dir() {
            std::fs::remove_dir_all(&target)
        } else {
            std::fs::remove_file(&target)
        };
        if let Err(error) = remove_result {
            failures.push((target, error.to_string()));
        }
    }
    failures
}

fn disposable_paths_for_worktree(worktree_path: &Path) -> Vec<String> {
    let mut paths = default_disposable_paths();
    paths.extend(profile_disposable_paths(worktree_path));
    stable_disposable_paths(paths)
}

fn default_disposable_paths() -> Vec<String> {
    DEFAULT_DISPOSABLE_PREFIXES
        .iter()
        .filter_map(|path| normalize_disposable_path(path))
        .collect()
}

fn profile_disposable_paths(worktree_path: &Path) -> Vec<String> {
    let profile_path = worktree_path.join(".burin/environment-profile.json");
    let Ok(contents) = std::fs::read_to_string(profile_path) else {
        return Vec::new();
    };
    let Some(profile) = parse_environment_profile(&contents) else {
        return Vec::new();
    };

    profile
        .artifact_policies
        .iter()
        .filter_map(|policy| {
            if !policy.strategy.is_disposable() {
                return None;
            }
            normalize_disposable_path(&policy.path)
        })
        .collect()
}

fn stable_disposable_paths(paths: Vec<String>) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut stable: Vec<String> = paths
        .into_iter()
        .filter(|path| seen.insert(path.clone()))
        .collect();
    stable.sort_by(|a, b| {
        a.matches('/')
            .count()
            .cmp(&b.matches('/').count())
            .then_with(|| a.cmp(b))
    });
    stable
}

fn normalize_disposable_path(raw: &str) -> Option<String> {
    let normalized = raw.trim().replace('\\', "/");
    let normalized = normalized.trim_matches('/').trim_start_matches("./");
    if is_safe_disposable_path(normalized) {
        Some(normalized.to_string())
    } else {
        None
    }
}

fn is_safe_disposable_path(path: &str) -> bool {
    if path.is_empty() || path == ".git" || path.starts_with(".git/") {
        return false;
    }
    let candidate = Path::new(path);
    if candidate.is_absolute() {
        return false;
    }
    path.split('/')
        .all(|component| !component.is_empty() && component != "." && component != "..")
}

fn status_path_matches_prefix(path: &str, prefix: &str) -> bool {
    let normalized = path.trim().trim_start_matches("./").replace('\\', "/");
    normalized == prefix
        || normalized
            .strip_prefix(prefix)
            .is_some_and(|rest| rest.starts_with('/'))
}

/// Age of the worktree: now minus the newest mtime under it (so a tree touched
/// in the last hour is correctly "young"). Falls back to a large age (very old)
/// when the path cannot be stat'd, since git already listed it.
fn worktree_age(path: &Path) -> Duration {
    let newest = newest_mtime(path).unwrap_or(SystemTime::UNIX_EPOCH);
    SystemTime::now()
        .duration_since(newest)
        .unwrap_or(Duration::ZERO)
}

/// Find the newest modification time at the top level of the worktree. We scan
/// the immediate entries (cheap) rather than walking the whole tree; an active
/// agent loop always touches top-level files (transcripts, source, `.git`).
fn newest_mtime(path: &Path) -> Option<SystemTime> {
    let mut newest: Option<SystemTime> = None;
    let read = std::fs::read_dir(path).ok()?;
    for entry in read.flatten() {
        if let Ok(meta) = entry.metadata() {
            if let Ok(mtime) = meta.modified() {
                newest = Some(match newest {
                    Some(current) if current >= mtime => current,
                    _ => mtime,
                });
            }
        }
    }
    // Include the directory's own mtime as a floor.
    if let Ok(meta) = std::fs::metadata(path) {
        if let Ok(mtime) = meta.modified() {
            newest = Some(match newest {
                Some(current) if current >= mtime => current,
                _ => mtime,
            });
        }
    }
    newest
}

/// Best-effort on-disk size via `du -sk`. Returns 0 on failure (size is
/// reporting-only; it never gates a removal).
fn dir_size(path: &Path) -> u64 {
    let output = crate::repo_command::repo_command("du")
        .args(["-sk"])
        .arg(path)
        .output();
    let Ok(out) = output else { return 0 };
    if !out.status.success() {
        return 0;
    }
    let stdout = String::from_utf8_lossy(&out.stdout);
    stdout
        .split_whitespace()
        .next()
        .and_then(|kb| kb.parse::<u64>().ok())
        .map(|kb| kb * 1024)
        .unwrap_or(0)
}

/// The absolute path of the worktree the command is running from (the process
/// cwd's enclosing git worktree). Best-effort.
fn current_worktree_path() -> Option<PathBuf> {
    let cwd = std::env::current_dir().ok()?;
    let output = project_git(&cwd)
        .args(["rev-parse", "--show-toplevel"])
        .output()
        .ok()?;
    if !output.status.success() {
        return Some(cwd);
    }
    let top = String::from_utf8_lossy(&output.stdout).trim().to_string();
    if top.is_empty() {
        Some(cwd)
    } else {
        Some(PathBuf::from(top))
    }
}

/// Directories that currently have a process with its cwd inside them, via
/// `lsof`. Best-effort: an empty set on any failure means we fall back to the
/// other guards (merged + age + clean) rather than over-deleting — but those
/// are themselves strong, and an active loop's tree is also young + dirty.
fn process_busy_paths() -> Vec<PathBuf> {
    // `lsof -w -d cwd` lists open cwd handles; the NAME column is the path.
    let output = crate::repo_command::repo_command("lsof")
        .args(["-w", "-d", "cwd", "-Fn"])
        .output();
    let Ok(out) = output else {
        return Vec::new();
    };
    let stdout = String::from_utf8_lossy(&out.stdout);
    stdout
        .lines()
        .filter_map(|line| line.strip_prefix('n'))
        .map(PathBuf::from)
        .collect()
}

/// Path-equality that tolerates trailing slashes / canonicalization noise.
fn paths_equal(a: &Path, b: &Path) -> bool {
    canonical(a) == canonical(b)
}

/// True when `inner` is `root` or nested inside it, comparing canonicalized
/// paths so that symlink differences do not produce a false negative. This
/// matters for the in-use guard: `lsof` reports symlink-resolved cwds (e.g.
/// `/private/tmp/...` on macOS) while `git worktree list` echoes the path as
/// it was created (`/tmp/...`). A raw `starts_with` would miss the match and
/// classify an actively-used worktree as reclaimable.
fn path_within(inner: &Path, root: &Path) -> bool {
    canonical(inner).starts_with(canonical(root))
}

/// Canonicalize a path, falling back to the original when it cannot be
/// resolved (e.g. a deleted entry) so callers degrade to a raw comparison
/// rather than dropping the path entirely.
fn canonical(path: &Path) -> PathBuf {
    path.canonicalize().unwrap_or_else(|_| path.to_path_buf())
}

/// Human-readable GB string for a byte count.
#[must_use]
pub fn format_gb(bytes: u64) -> String {
    let gb = bytes as f64 / 1_073_741_824.0;
    format!("{gb:.2} GB")
}

/// Human-readable age string.
fn format_age(age: Duration) -> String {
    let secs = age.as_secs();
    if secs < 60 {
        format!("{secs}s")
    } else if secs < 3_600 {
        format!("{}m", secs / 60)
    } else if secs < 86_400 {
        format!("{}h", secs / 3_600)
    } else {
        format!("{}d", secs / 86_400)
    }
}

/// Render the user-facing report: per-worktree listing, totals, and the
/// dry-run/apply summary.
#[must_use]
pub fn render_report(
    classified: &[ClassifiedWorktree],
    opts: PruneOptions,
    outcome: Option<&PruneOutcome>,
) -> String {
    let mut lines = Vec::new();
    let total_bytes: u64 = classified.iter().map(|c| c.entry.size_bytes).sum();
    let reclaimable_bytes: u64 = classified
        .iter()
        .filter(|c| c.verdict.is_reclaimable())
        .map(|c| c.entry.size_bytes)
        .sum();
    let reclaimable_count = classified
        .iter()
        .filter(|c| c.verdict.is_reclaimable())
        .count();

    lines.push(format!(
        "Worktrees: {} total, {} on disk, {} reclaimable ({})",
        classified.len(),
        format_gb(total_bytes),
        reclaimable_count,
        format_gb(reclaimable_bytes)
    ));
    lines.push(String::new());

    for item in classified {
        let name = item
            .entry
            .path
            .file_name()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_else(|| item.entry.path.display().to_string());
        let branch = item.entry.branch.as_deref().unwrap_or("(detached)");
        let status = match item.verdict {
            Classification::Reclaimable => "RECLAIMABLE".to_string(),
            Classification::Protected(reason) => format!("keep, {}", reason.label()),
        };
        lines.push(format!(
            "  [{status}] {name}  ({branch}, {}, {})",
            format_age(item.entry.age),
            format_gb(item.entry.size_bytes),
        ));
    }
    lines.push(String::new());

    match outcome {
        None => {
            if reclaimable_count == 0 {
                lines.push("Nothing reclaimable. Disk is tidy.".to_string());
            } else {
                lines.push(format!(
                    "DRY RUN. Would reclaim {} across {} worktree(s). Re-run with `/worktree-prune --apply` to remove.",
                    format_gb(reclaimable_bytes),
                    reclaimable_count
                ));
            }
        }
        Some(out) => {
            lines.push(format!(
                "Removed {} worktree(s), reclaimed {}.",
                out.removed.len(),
                format_gb(out.reclaimed_bytes())
            ));
            for (path, error) in &out.failed {
                lines.push(format!("  failed: {} — {error}", path.display()));
            }
        }
    }
    let _ = opts;
    lines.join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn base_entry() -> WorktreeEntry {
        // A textbook reclaimable worktree: linked, clean, merged, old, idle.
        WorktreeEntry {
            path: PathBuf::from("/tmp/wt-old-merged"),
            branch: Some("feat/done".to_string()),
            is_main: false,
            is_current: false,
            has_process: false,
            dirty: false,
            unpushed: false,
            merged: true,
            abandoned: false,
            age: Duration::from_secs(2 * 60 * 60),
            size_bytes: 3 * 1_073_741_824,
        }
    }

    #[test]
    fn clean_merged_old_idle_is_reclaimable() {
        assert_eq!(
            classify(&base_entry(), DEFAULT_MIN_AGE),
            Classification::Reclaimable
        );
    }

    #[test]
    fn abandoned_detached_old_is_reclaimable() {
        let mut entry = base_entry();
        entry.branch = None;
        entry.merged = false;
        entry.abandoned = true;
        assert_eq!(
            classify(&entry, DEFAULT_MIN_AGE),
            Classification::Reclaimable
        );
    }

    #[test]
    fn main_checkout_is_never_reclaimable() {
        let mut entry = base_entry();
        entry.is_main = true;
        assert_eq!(
            classify(&entry, DEFAULT_MIN_AGE),
            Classification::Protected(ProtectReason::MainCheckout)
        );
    }

    #[test]
    fn current_worktree_is_protected_even_if_clean_and_merged() {
        let mut entry = base_entry();
        entry.is_current = true;
        assert_eq!(
            classify(&entry, DEFAULT_MIN_AGE),
            Classification::Protected(ProtectReason::CurrentWorktree)
        );
    }

    #[test]
    fn busy_worktree_is_protected() {
        let mut entry = base_entry();
        entry.has_process = true;
        assert_eq!(
            classify(&entry, DEFAULT_MIN_AGE),
            Classification::Protected(ProtectReason::InUse)
        );
    }

    #[test]
    fn dirty_worktree_is_protected() {
        let mut entry = base_entry();
        entry.dirty = true;
        assert_eq!(
            classify(&entry, DEFAULT_MIN_AGE),
            Classification::Protected(ProtectReason::Dirty)
        );
    }

    #[test]
    fn unpushed_worktree_is_protected() {
        let mut entry = base_entry();
        entry.unpushed = true;
        assert_eq!(
            classify(&entry, DEFAULT_MIN_AGE),
            Classification::Protected(ProtectReason::Unpushed)
        );
    }

    #[test]
    fn unmerged_non_abandoned_worktree_is_protected() {
        let mut entry = base_entry();
        entry.merged = false;
        entry.abandoned = false;
        assert_eq!(
            classify(&entry, DEFAULT_MIN_AGE),
            Classification::Protected(ProtectReason::NotMerged)
        );
    }

    #[test]
    fn too_young_worktree_is_protected() {
        let mut entry = base_entry();
        entry.age = Duration::from_secs(10 * 60); // 10 min < 60 min floor
        assert_eq!(
            classify(&entry, DEFAULT_MIN_AGE),
            Classification::Protected(ProtectReason::TooYoung)
        );
    }

    #[test]
    fn min_age_floor_is_configurable() {
        let mut entry = base_entry();
        entry.age = Duration::from_secs(10 * 60);
        // With a 5-minute floor, a 10-minute-old tree is now old enough.
        assert_eq!(
            classify(&entry, Duration::from_secs(5 * 60)),
            Classification::Reclaimable
        );
    }

    #[test]
    fn structural_guards_win_over_age() {
        // An in-use worktree is protected by InUse, never reaching the age check.
        let mut entry = base_entry();
        entry.has_process = true;
        entry.age = Duration::from_secs(10 * 24 * 60 * 60);
        assert_eq!(
            classify(&entry, DEFAULT_MIN_AGE),
            Classification::Protected(ProtectReason::InUse)
        );
    }

    #[test]
    fn dirty_wins_over_merged_and_age() {
        // Even a merged, old worktree is kept if it has unsalvaged edits.
        let mut entry = base_entry();
        entry.dirty = true;
        entry.merged = true;
        entry.age = Duration::from_secs(10 * 24 * 60 * 60);
        assert_eq!(
            classify(&entry, DEFAULT_MIN_AGE),
            Classification::Protected(ProtectReason::Dirty)
        );
    }

    // ---- status_has_real_edits ------------------------------------------

    #[test]
    fn empty_status_is_clean() {
        assert!(!status_has_real_edits(""));
    }

    #[test]
    fn build_artifacts_only_is_clean() {
        let status =
            " M target/debug/foo\n?? .build/x\n M .harn/state.json\n?? node_modules/pkg/\n";
        assert!(!status_has_real_edits(status));
    }

    #[test]
    fn default_cache_artifacts_are_clean() {
        let status = "?? Pods/Alamofire\n?? .venv/bin/python\n?? venv/bin/python\n";
        assert!(!status_has_real_edits(status));
    }

    #[test]
    fn profile_artifacts_only_are_clean() {
        let disposable_paths = vec!["frontend/node_modules".to_string(), "ios/Pods".to_string()];
        let status = "?? frontend/node_modules/react/index.js\n?? ios/Pods/Alamofire\n";
        assert!(!status_has_real_edits_with_paths(status, &disposable_paths));
    }

    #[test]
    fn real_source_edit_is_dirty() {
        let status = " M src/main.rs\n M target/debug/foo\n";
        assert!(status_has_real_edits(status));
    }

    #[test]
    fn untracked_source_is_dirty() {
        assert!(status_has_real_edits("?? notes.md\n"));
    }

    #[test]
    fn ds_store_only_is_clean() {
        assert!(!status_has_real_edits("?? .DS_Store\n"));
    }

    #[test]
    fn rename_destination_is_inspected() {
        // A rename into a disposable path is disposable.
        assert!(!status_has_real_edits("R  old.rs -> target/old.rs\n"));
        // A rename into a real path is a real edit.
        assert!(status_has_real_edits("R  target/x -> src/x.rs\n"));
    }

    #[test]
    fn disposable_prefixes_match_only_exact_path_or_children() {
        let disposable_paths = vec![".DS_Store".to_string(), "target".to_string()];
        assert!(!status_has_real_edits_with_paths(
            "?? target/debug/app\n?? .DS_Store\n",
            &disposable_paths
        ));
        assert!(status_has_real_edits_with_paths(
            "?? target-notes.md\n?? .DS_Store.backup\n",
            &disposable_paths
        ));
    }

    #[test]
    fn profile_disposable_paths_load_safe_non_sync_policies() {
        let temp = tempfile::tempdir().expect("temp");
        let burin_dir = temp.path().join(".burin");
        std::fs::create_dir_all(&burin_dir).expect("burin dir");
        std::fs::write(
            burin_dir.join("environment-profile.json"),
            r#"{
              "artifactPolicies": [
                {"path": "frontend/node_modules", "strategy": "linkOrInstallFromLockfile"},
                {"path": "ios/Pods", "strategy": "isolatePerWorktree"},
                {"path": ".venv", "strategy": "exclude"},
                {"path": ".burin/mcp.json", "strategy": "syncFromMain"},
                {"path": "../outside", "strategy": "exclude"},
                {"path": ".git/hooks", "strategy": "exclude"}
              ]
            }"#,
        )
        .expect("profile");

        let paths = profile_disposable_paths(temp.path());
        assert!(paths.contains(&"frontend/node_modules".to_string()));
        assert!(paths.contains(&"ios/Pods".to_string()));
        assert!(paths.contains(&".venv".to_string()));
        assert!(!paths.contains(&".burin/mcp.json".to_string()));
        assert!(!paths.contains(&"../outside".to_string()));
        assert!(!paths.contains(&".git/hooks".to_string()));
    }

    #[test]
    fn malformed_profile_policy_fails_closed() {
        let temp = tempfile::tempdir().expect("temp");
        let burin_dir = temp.path().join(".burin");
        std::fs::create_dir_all(&burin_dir).expect("burin dir");
        std::fs::write(
            burin_dir.join("environment-profile.json"),
            r#"{
              "artifactPolicies": [
                {"path": "node_modules", "strategy": "exclude"},
                {"path": "target"}
              ]
            }"#,
        )
        .expect("profile");

        assert!(profile_disposable_paths(temp.path()).is_empty());
    }

    #[cfg(unix)]
    #[test]
    fn cleanup_disposable_artifacts_removes_nothing_behind_a_link() {
        use std::os::unix::fs::symlink;
        let temp = tempfile::tempdir().expect("temp");
        let (worktree, other) = (temp.path().join("worktree"), temp.path().join("other"));
        std::fs::create_dir_all(worktree.join(".burin")).expect("worktree");
        std::fs::create_dir_all(other.join("Pods/kept")).expect("other");
        std::fs::write(
            worktree.join(".burin/environment-profile.json"),
            r#"{"artifactPolicies": [{"path": "ios/Pods", "strategy": "isolatePerWorktree"}]}"#,
        )
        .expect("profile");
        symlink(&other, worktree.join("ios")).expect("linked parent");
        symlink(&other, worktree.join("node_modules")).expect("linked leaf");
        let inside = std::fs::canonicalize(temp.path()).expect("temp folder");
        for link in ["ios/Pods", "node_modules"] {
            let target = std::fs::canonicalize(worktree.join(link)).expect("target");
            assert!(target.starts_with(&inside));
        }

        let failures = cleanup_disposable_artifacts(&worktree);

        assert_eq!(failures.len(), 1, "{failures:?}");
        let named = format!("{} is a link", worktree.join("ios").display());
        assert!(failures[0].1.starts_with(&named), "{failures:?}");
        assert!(other.join("Pods/kept").exists());
        assert!(std::fs::symlink_metadata(worktree.join("node_modules")).is_err());
    }

    #[test]
    fn cleanup_disposable_artifacts_removes_default_and_profile_paths() {
        let temp = tempfile::tempdir().expect("temp");
        std::fs::create_dir_all(temp.path().join("node_modules/pkg")).expect("node_modules");
        std::fs::create_dir_all(temp.path().join("ios/Pods/Alamofire")).expect("pods");
        std::fs::write(temp.path().join("notes.md"), "keep").expect("notes");
        let burin_dir = temp.path().join(".burin");
        std::fs::create_dir_all(&burin_dir).expect("burin dir");
        std::fs::write(
            burin_dir.join("environment-profile.json"),
            r#"{"artifactPolicies": [{"path": "ios/Pods", "strategy": "isolatePerWorktree"}]}"#,
        )
        .expect("profile");

        let failures = cleanup_disposable_artifacts(temp.path());
        assert!(failures.is_empty(), "{failures:?}");
        assert!(!temp.path().join("node_modules").exists());
        assert!(!temp.path().join("ios/Pods").exists());
        assert!(temp.path().join("notes.md").exists());
    }

    // ---- parse_porcelain ------------------------------------------------

    #[test]
    fn parses_porcelain_with_branches_and_detached() {
        let stdout = "\
worktree /repo/main
HEAD aaaa
branch refs/heads/fix/meter

worktree /tmp/wt-detached
HEAD bbbb
detached

worktree /tmp/wt-feat
HEAD cccc
branch refs/heads/feat/x
";
        let records = parse_porcelain(stdout);
        assert_eq!(records.len(), 3);
        assert_eq!(records[0].path, "/repo/main");
        assert_eq!(records[0].branch.as_deref(), Some("fix/meter"));
        assert_eq!(records[1].path, "/tmp/wt-detached");
        assert_eq!(records[1].branch, None);
        assert_eq!(records[2].branch.as_deref(), Some("feat/x"));
    }

    // ---- parse_options --------------------------------------------------

    #[test]
    fn parse_options_defaults_to_dry_run() {
        let opts = parse_options(&[]).expect("ok");
        assert!(!opts.apply);
        assert_eq!(opts.min_age, DEFAULT_MIN_AGE);
    }

    #[test]
    fn parse_options_apply_flag() {
        assert!(parse_options(&["--apply".to_string()]).expect("ok").apply);
        assert!(parse_options(&["apply".to_string()]).expect("ok").apply);
    }

    #[test]
    fn parse_options_min_age() {
        let opts = parse_options(&["--min-age".to_string(), "30".to_string()]).expect("ok");
        assert_eq!(opts.min_age, Duration::from_secs(30 * 60));
        let opts2 = parse_options(&["--min-age=15".to_string()]).expect("ok");
        assert_eq!(opts2.min_age, Duration::from_secs(15 * 60));
    }

    #[test]
    fn parse_options_rejects_unknown_flag() {
        assert!(parse_options(&["--nuke".to_string()]).is_err());
    }

    #[test]
    fn parse_options_rejects_bad_min_age() {
        assert!(parse_options(&["--min-age".to_string(), "soon".to_string()]).is_err());
        assert!(parse_options(&["--min-age".to_string()]).is_err());
    }

    // ---- render_report --------------------------------------------------

    fn classified_fixture() -> Vec<ClassifiedWorktree> {
        let reclaimable = base_entry();
        let mut protected = base_entry();
        protected.path = PathBuf::from("/tmp/wt-busy");
        protected.has_process = true;
        protected.size_bytes = 1_073_741_824;
        vec![
            ClassifiedWorktree {
                verdict: classify(&reclaimable, DEFAULT_MIN_AGE),
                entry: reclaimable,
            },
            ClassifiedWorktree {
                verdict: classify(&protected, DEFAULT_MIN_AGE),
                entry: protected,
            },
        ]
    }

    #[test]
    fn dry_run_report_shows_reclaimable_and_protected() {
        let classified = classified_fixture();
        let report = render_report(&classified, PruneOptions::default(), None);
        assert!(report.contains("2 total"));
        assert!(report.contains("1 reclaimable"));
        assert!(report.contains("RECLAIMABLE"));
        assert!(report.contains("keep, in use"));
        assert!(report.contains("DRY RUN"));
        assert!(report.contains("--apply"));
    }

    #[test]
    fn apply_report_states_reclaimed() {
        let classified = classified_fixture();
        let outcome = PruneOutcome {
            removed: vec![(PathBuf::from("/tmp/wt-old-merged"), 3 * 1_073_741_824)],
            failed: vec![],
        };
        let report = render_report(
            &classified,
            PruneOptions {
                apply: true,
                min_age: DEFAULT_MIN_AGE,
            },
            Some(&outcome),
        );
        assert!(report.contains("Removed 1 worktree(s)"));
        assert!(report.contains("reclaimed 3.00 GB"));
    }

    #[test]
    fn empty_reclaimable_dry_run_says_tidy() {
        let mut protected = base_entry();
        protected.is_main = true;
        let classified = vec![ClassifiedWorktree {
            verdict: classify(&protected, DEFAULT_MIN_AGE),
            entry: protected,
        }];
        let report = render_report(&classified, PruneOptions::default(), None);
        assert!(report.contains("tidy"));
    }

    #[test]
    fn format_gb_is_two_decimals() {
        assert_eq!(format_gb(1_073_741_824), "1.00 GB");
        assert_eq!(format_gb(0), "0.00 GB");
    }

    #[test]
    fn path_within_matches_nested_and_self() {
        let temp = tempfile::tempdir().expect("temp");
        let root = temp.path().join("wt");
        let nested = root.join("sub/dir");
        std::fs::create_dir_all(&nested).expect("nested");
        assert!(path_within(&root, &root));
        assert!(path_within(&nested, &root));
        assert!(!path_within(&root, &nested));
    }

    #[test]
    #[cfg(unix)]
    fn path_within_resolves_symlinked_busy_path() {
        // Mirrors the macOS reality where `lsof` reports the symlink-resolved
        // cwd while `git worktree list` echoes the symlink path. A raw
        // `starts_with` would miss this; canonicalization must catch it.
        let temp = tempfile::tempdir().expect("temp");
        let real_root = temp.path().join("real-wt");
        std::fs::create_dir_all(real_root.join("pkg")).expect("real");
        let link_root = temp.path().join("linked-wt");
        std::os::unix::fs::symlink(&real_root, &link_root).expect("symlink");

        // git echoes the symlinked worktree path; lsof reports the resolved cwd.
        let busy_resolved = real_root.join("pkg");
        assert!(path_within(&busy_resolved, &link_root));
    }
}
