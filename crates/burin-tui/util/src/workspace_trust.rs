//! Which folders the person has trusted.
//!
//! This sits in the shared crate because the Git constructor
//! ([`crate::project_git`]) asks it before every call.
//! `burin_tui_permissions::permission_policy` re-exports it next to the policy
//! that turns the answer into permissions.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};
use std::time::{Duration, Instant};

use anyhow::{anyhow, Result};
use serde_json::{json, Value};

use crate::privacy_profile::{self, InvalidPrivacyProfile, PrivacyProfile};
use crate::sha256::sha256_hex;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TrustLevel {
    Trusted,
    Untrusted,
}

/// The folders trusted for this run only, as `--trust-workspace` asks.
static TRUSTED_FOR_RUN: Mutex<BTreeSet<String>> = Mutex::new(BTreeSet::new());

/// Trust `project_root` until this process ends, without recording it.
pub fn declare_trusted_for_run(project_root: &str) {
    TRUSTED_FOR_RUN
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .insert(workspace_trust_id(project_root));
}

/// Whether `directory` may run its own code. A run that treats the folder as
/// data says no whatever the ledger holds.
pub fn allows_project_programs(directory: &Path) -> bool {
    if crate::workspace_authority::WorkspaceAuthority::current().is_data_only() {
        return false;
    }
    trusted_for_run(directory)
        || effective_workspace_trust(&directory.to_string_lossy(), None) == TrustLevel::Trusted
}

fn trusted_for_run(directory: &Path) -> bool {
    TRUSTED_FOR_RUN
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .contains(&workspace_trust_id(&directory.to_string_lossy()))
}

// ---- workspace trust ---------------------------------------------------------
//
// The workspace-trust ledger: `~/.burin/workspace-trust.json`, one entry per
// project root, keyed by a SHA-256 of the realpath-normalized path.
//
// Read and write live together on purpose. The ledger is shared with the macOS
// IDE's `WorkspaceTrustStore`, so its schema and file mode are a cross-surface
// contract rather than a local detail, and a writer sitting apart from the
// reader is how the two drift.

fn workspace_trust_path_override_allowed() -> bool {
    crate::test_only_override::test_only_overrides_allowed()
}

/// `path` against the current directory, unresolved links kept.
pub fn absolutize(path: &str) -> PathBuf {
    let p = PathBuf::from(path);
    if p.is_absolute() {
        return p;
    }
    std::env::current_dir().map(|cwd| cwd.join(&p)).unwrap_or(p)
}

/// `~/.burin/workspace-trust.json`, honoring the test-only override env.
pub fn workspace_trust_path() -> PathBuf {
    if let Ok(override_path) = std::env::var("BURIN_WORKSPACE_TRUST_PATH") {
        if !override_path.is_empty() && workspace_trust_path_override_allowed() {
            return absolutize(&override_path);
        }
    }
    crate::paths::burin_home()
        .unwrap_or_else(|| PathBuf::from(".").join(".burin"))
        .join("workspace-trust.json")
}

pub fn normalized_project_root(project_root: &str) -> String {
    let resolved = absolutize(project_root);
    std::fs::canonicalize(&resolved)
        .unwrap_or(resolved)
        .to_string_lossy()
        .into_owned()
}

pub fn workspace_trust_id(project_root: &str) -> String {
    workspace_trust_identity(project_root).id
}

pub struct WorkspaceTrustIdentity {
    pub id: String,
    pub path: String,
}

/// All host projections use the same physical path and identity as the writer.
pub fn workspace_trust_identity(project_root: &str) -> WorkspaceTrustIdentity {
    let path = normalized_project_root(project_root);
    let id = format!("sha256:{}", sha256_hex(path.as_bytes()));
    WorkspaceTrustIdentity { id, path }
}

fn matches_workspace(entry: &Value, identity: &WorkspaceTrustIdentity) -> bool {
    if entry.get("id").and_then(Value::as_str) == Some(identity.id.as_str()) {
        return true;
    }
    // Foundation can preserve a system alias that Rust resolves physically.
    // Admit an old spelling only when its stored id really hashes that path.
    let Some(path) = entry.get("path").and_then(Value::as_str) else {
        return false;
    };
    entry.get("id").and_then(Value::as_str)
        == Some(format!("sha256:{}", sha256_hex(path.as_bytes())).as_str())
        && normalized_project_root(path) == identity.path
}

pub fn trust_entry_for_root<'a>(entries: &'a [Value], project_root: &str) -> Option<&'a Value> {
    let identity = workspace_trust_identity(project_root);
    // Conflicting old spellings cannot turn an explicit revocation into trust.
    entries
        .iter()
        .find(|entry| {
            entry.get("trustLevel").and_then(Value::as_str) == Some("untrusted")
                && matches_workspace(entry, &identity)
        })
        .or_else(|| {
            // A changed alias must never move an old grant to a new target.
            // Only an explicit new decision adopts a noncanonical grant.
            entries.iter().find(|entry| {
                entry.get("id").and_then(Value::as_str) == Some(identity.id.as_str())
                    && (entry.get("trustLevel").and_then(Value::as_str) != Some("trusted")
                        || verified_derived_parent(entry).is_ok())
            })
        })
}

/// Whether an answer for `folder` counts for that folder alone.
fn covers_only_itself(folder: &str) -> bool {
    let (Some(home), Some(burin_home)) = (crate::paths::home_dir(), crate::paths::burin_home())
    else {
        return false;
    };
    crate::paths::folders_that_are_no_project(&std::env::temp_dir(), &home, &burin_home)
        .contains(&PathBuf::from(normalized_project_root(folder)))
}

fn verified_derived_parent(entry: &Value) -> Result<Option<WorkspaceTrustIdentity>> {
    let Some(derived) = entry
        .get("derivedFrom")
        .filter(|derived| !derived.is_null())
    else {
        return Ok(None);
    };
    let parent = derived
        .get("path")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("derived trust has no parent path"))?;
    let identity = workspace_trust_identity(parent);
    if derived.get("id").and_then(Value::as_str) != Some(identity.id.as_str()) {
        return Err(anyhow!("derived trust parent no longer matches its physical identity; forget this folder's old trust decision before recording a new grant"));
    }
    if covers_only_itself(&identity.path) {
        return Err(anyhow!(
            "trust in {} covers only that folder",
            identity.path
        ));
    }
    Ok(Some(identity))
}

pub fn workspace_trust_record_at(ledger_path: &Path, project_root: &str) -> Option<Value> {
    let ledger = read_trust_ledger(ledger_path);
    trust_entry_for_root(ledger.get("entries")?.as_array()?, project_root).cloned()
}

pub fn workspace_trust_level(project_root: &str) -> Option<TrustLevel> {
    workspace_trust_level_at(project_root, &workspace_trust_path())
}

/// Whether this exact path has a recorded trust decision, either answer. The
/// first-run contract asks about trust only when it has none, as the IDE does.
pub fn workspace_trust_recorded(project_root: &str) -> bool {
    workspace_trust_record_at(&workspace_trust_path(), project_root).is_some()
}

/// The main checkout of a linked worktree, never a path-shaped guess.
/// Git supplies the repository membership and its first porcelain entry is
/// the main checkout. Canonical paths prevent `/var` and symlink aliases from
/// changing the ledger identity or accepting a neighboring directory.
pub fn linked_worktree_parent(project_root: &str) -> Option<String> {
    let root = std::fs::canonicalize(project_root).ok()?;
    let git = |args: &[&str]| {
        let output = crate::project_git::project_git(&root)
            .args(args)
            .env_remove("GIT_DIR")
            .env_remove("GIT_WORK_TREE")
            .env_remove("GIT_COMMON_DIR")
            .output()
            .ok()?;
        output
            .status
            .success()
            .then(|| String::from_utf8(output.stdout).ok())?
    };
    let top = git(&["rev-parse", "--show-toplevel"])?;
    if std::fs::canonicalize(top.trim_end_matches(&['\n', '\r'][..])).ok()? != root {
        return None;
    }
    let listing = git(&["worktree", "list", "--porcelain"])?;
    let paths = listing
        .lines()
        .filter_map(|line| line.strip_prefix("worktree "))
        .filter_map(|path| std::fs::canonicalize(path).ok())
        .collect::<Vec<_>>();
    let parent = paths.first()?;
    if parent == &root || !paths.iter().skip(1).any(|path| path == &root) {
        return None;
    }
    Some(parent.to_string_lossy().into_owned())
}

/// One open/use-time write, before a session consults permissions. Evaluation
/// itself only reads the ledger, so revocation is never silently undone by a
/// later tool call. Existing decisions, including distrust, always win.
pub fn record_discovered_worktree_trust(
    project_root: &str,
    now_iso: &str,
) -> Result<Option<Value>> {
    if !crate::permissions_config::inherit_worktree_trust()
        || workspace_trust_level(project_root).is_some()
    {
        return Ok(None);
    }
    let Some(parent) = linked_worktree_parent(project_root) else {
        return Ok(None);
    };
    record_derived_workspace_trust(
        project_root,
        DerivedTrust {
            parent_root: &parent,
            operation: "git-worktree-open",
        },
        now_iso,
    )
    .map(Some)
}

pub fn workspace_trust_level_at(project_root: &str, ledger_path: &Path) -> Option<TrustLevel> {
    workspace_trust_level_in(&read_trust_ledger(ledger_path), project_root)
}

fn workspace_trust_level_in(ledger: &Value, project_root: &str) -> Option<TrustLevel> {
    let entry = trust_entry_for_root(ledger.get("entries")?.as_array()?, project_root)?;
    match entry.get("trustLevel").and_then(Value::as_str) {
        Some("trusted") => Some(TrustLevel::Trusted),
        Some("untrusted") => Some(TrustLevel::Untrusted),
        _ => None,
    }
}

/// If this root has recorded derived trust, include its source's restrictions
/// alongside the worktree-local policy. The merger strips all grants, so this
/// source can carry ask/deny restrictions, never inherited authority.
pub fn inherited_policy_parent_at(project_root: &str, ledger_path: &Path) -> Option<String> {
    let entry = workspace_trust_record_at(ledger_path, project_root)?;
    if entry.get("trustLevel").and_then(Value::as_str) != Some("trusted") {
        return None;
    }
    Some(verified_derived_parent(&entry).ok()??.path)
}

/// Trust that follows from Burin having created the directory itself.
///
/// Workspace trust gates code and configuration that arrived from somewhere
/// else. The personal-assistant workspace has none by construction: Burin makes
/// it empty and private inside the user's own home, and there is no folder the
/// user could have trusted before the session that creates it. Left untrusted
/// it would deny every write, command, and network call an assistant session
/// exists to make (bc#6486).
///
/// Only the default location qualifies. An explicit trust decision still wins,
/// so a user who records this root as untrusted keeps that answer.
fn burin_provisioned_workspace_trust(project_root: &str) -> Option<TrustLevel> {
    let provisioned = crate::workspace_mode::default_assistant_workspace_root()?;
    let provisioned = normalized_project_root(&provisioned.to_string_lossy());
    (normalized_project_root(project_root) == provisioned).then_some(TrustLevel::Trusted)
}

/// How often a running reply looks at the trust ledger and the privacy limit.
pub const TRUST_POLL: Duration = Duration::from_secs(1);
/// How long an unreadable file may be a write in progress.
const UNREADABLE_LEDGER_GRACE: Duration = Duration::from_secs(3);

/// What to tell the person whose reply ended because of [`TrustWatch`]. Call it
/// after [`crate::started_programs::end_all`].
#[must_use]
pub fn trust_taken_away_notice(project_root: &Path) -> String {
    use crate::localization::translate;
    let stopped = translate("Burin stopped this reply because the folder is no longer trusted.");
    if crate::started_programs::may_have_left_one(project_root) {
        let left = translate("A server it started in the background may still be running.");
        return format!("{stopped} {left}");
    }
    stopped.to_string()
}

#[must_use]
pub fn privacy_tightened_notice() -> &'static str {
    crate::localization::translate(
        "Burin stopped this reply because your privacy settings changed.",
    )
}

/// What a running reply may no longer count on.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TakenAway {
    Trust,
    PrivacyLimit,
}

/// Notices that a folder's trust was taken away or the privacy limit tightened
/// while a reply runs, which another window or another Burin app can do at any
/// time. A reply keeps what it started with, so its owner has to stop it.
#[derive(Debug)]
pub struct TrustWatch {
    project_root: String,
    /// `None` when the trust was given for this run alone.
    trusted: Option<bool>,
    unreadable_since: Option<Instant>,
    /// The limit the engine started with, until it is reported as lost.
    privacy: Option<PrivacyProfile>,
    privacy_unreadable_since: Option<Instant>,
}

impl TrustWatch {
    pub fn new(project_root: &str, follows_trust: bool, privacy: Option<PrivacyProfile>) -> Self {
        Self {
            project_root: project_root.to_string(),
            trusted: follows_trust.then(|| allows_project_programs(Path::new(project_root))),
            unreadable_since: None,
            privacy,
            privacy_unreadable_since: None,
        }
    }

    pub fn project_root(&self) -> &str {
        &self.project_root
    }

    /// What was lost since the last look. Each loss is reported once.
    pub fn taken_away(&mut self) -> Option<TakenAway> {
        let now = Instant::now();
        // First, because its restart also takes up the folder's trust.
        if self.privacy.is_some() && self.privacy_tightened(privacy_profile::load(), now) {
            return Some(TakenAway::PrivacyLimit);
        }
        self.taken_away_at(&workspace_trust_path(), now)
            .then_some(TakenAway::Trust)
    }

    fn privacy_tightened(
        &mut self,
        saved: Result<Option<PrivacyProfile>, InvalidPrivacyProfile>,
        now: Instant,
    ) -> bool {
        let Some(started) = &self.privacy else {
            return false;
        };
        let tightened = match saved {
            Ok(saved) => {
                self.privacy_unreadable_since = None;
                saved.unwrap_or_default().is_tighter_than(started)
            }
            Err(_) => {
                let since = *self.privacy_unreadable_since.get_or_insert(now);
                now.duration_since(since) >= UNREADABLE_LEDGER_GRACE
            }
        };
        if tightened {
            self.privacy = None;
        }
        tightened
    }

    fn taken_away_at(&mut self, ledger_path: &Path, now: Instant) -> bool {
        let Some(was_trusted) = self.trusted else {
            return false;
        };
        // Trust given for this run only was never in the ledger.
        if trusted_for_run(Path::new(&self.project_root)) {
            return false;
        }
        let trusted = match read_trust_ledger_for_update(ledger_path) {
            Ok(ledger) => {
                self.unreadable_since = None;
                !crate::workspace_authority::WorkspaceAuthority::current().is_data_only()
                    && workspace_trust_level_in(&ledger, &self.project_root)
                        .or_else(|| burin_provisioned_workspace_trust(&self.project_root))
                        == Some(TrustLevel::Trusted)
            }
            Err(_) => {
                let since = *self.unreadable_since.get_or_insert(now);
                was_trusted && now.duration_since(since) < UNREADABLE_LEDGER_GRACE
            }
        };
        self.trusted = Some(trusted);
        was_trusted && !trusted
    }
}

pub fn effective_workspace_trust(project_root: &str, explicit: Option<TrustLevel>) -> TrustLevel {
    effective_workspace_trust_at(project_root, explicit, &workspace_trust_path())
}

pub fn effective_workspace_trust_at(
    project_root: &str,
    explicit: Option<TrustLevel>,
    ledger_path: &Path,
) -> TrustLevel {
    explicit
        .or_else(|| workspace_trust_level_at(project_root, ledger_path))
        .or_else(|| burin_provisioned_workspace_trust(project_root))
        .unwrap_or(TrustLevel::Untrusted)
}

/// What the ledger holds for one project root.
///
/// `Forget` is not "untrusted": it removes the entry so the root falls back to
/// whatever the defaults say, which is how a user undoes a decision rather than
/// reversing it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TrustDecision {
    Trust,
    Distrust,
    Forget,
}

impl TrustDecision {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Trust => "trust",
            Self::Distrust => "distrust",
            Self::Forget => "forget",
        }
    }

    fn recorded_level(self) -> Option<&'static str> {
        match self {
            Self::Trust => Some("trusted"),
            Self::Distrust => Some("untrusted"),
            Self::Forget => None,
        }
    }
}

/// Apply `decision` to `project_root` and return the resulting ledger entry.
///
/// `createdAt` survives an update,
/// `path` is stored normalized, and the file is written owner-only. The IDE and
/// the terminal app read the same file, so a schema difference here would let
/// one surface silently disagree with the other about the same folder.
pub fn record_workspace_trust(
    project_root: &str,
    decision: TrustDecision,
    now_iso: &str,
) -> Result<Value> {
    record_workspace_trust_at(&workspace_trust_path(), project_root, decision, now_iso)
}

/// The native projection supplies its captured ledger path to the same writer.
pub fn record_workspace_trust_at(
    path: &Path,
    project_root: &str,
    decision: TrustDecision,
    now_iso: &str,
) -> Result<Value> {
    let identity = workspace_trust_identity(project_root);
    let id = &identity.id;
    let normalized = &identity.path;
    update_trust_ledger(path, |ledger| {
        let entries = trust_entries_mut(ledger);
        let matching: Vec<usize> = entries
            .iter()
            .enumerate()
            .filter_map(|(index, entry)| matches_workspace(entry, &identity).then_some(index))
            .collect();
        let existing = matching
            .iter()
            .copied()
            .find(|index| entries[*index].get("id").and_then(Value::as_str) == Some(id.as_str()))
            .or_else(|| matching.first().copied());

        let entry = match (decision.recorded_level(), existing) {
            (None, Some(_)) => {
                entries.retain(|entry| !matches_workspace(entry, &identity));
                Value::Null
            }
            (None, None) => Value::Null,
            (Some(level), Some(index)) => {
                let created_at = entries[index]
                    .get("createdAt")
                    .and_then(Value::as_str)
                    .unwrap_or(now_iso)
                    .to_string();
                for matching_index in matching {
                    let updated = &mut entries[matching_index];
                    if level == "trusted" {
                        if let Some(parent) = verified_derived_parent(updated)? {
                            updated["derivedFrom"]["path"] = json!(parent.path);
                            updated["derivedFrom"]["id"] = json!(parent.id);
                        }
                    }
                    updated["trustLevel"] = json!(level);
                    updated["updatedAt"] = json!(now_iso);
                }
                entries[index]["id"] = json!(id);
                entries[index]["path"] = json!(normalized);
                entries[index]["createdAt"] = json!(created_at);
                entries[index].clone()
            }
            (Some(level), None) => {
                let entry = trust_entry(id, normalized, level, now_iso, now_iso);
                entries.push(entry.clone());
                entry
            }
        };

        Ok(json!({
            "decision": decision.as_str(),
            "path": path.to_string_lossy(),
            "projectRoot": normalized,
            "entry": entry,
            "removed": decision == TrustDecision::Forget && existing.is_some(),
        }))
    })
}

/// Where a derived trust record came from, recorded on the entry itself.
///
/// `operation` names the Burin action that created or discovered the linked
/// worktree, so a reader can audit why this path received trust.
#[derive(Debug, Clone, Copy)]
pub struct DerivedTrust<'a> {
    pub parent_root: &'a str,
    pub operation: &'a str,
}

/// Grant trust to a directory derived from an already trusted checkout,
/// recording where the trust came from. Callers must establish provenance:
/// Burin just created the path, or Git proves it is a linked worktree.
///
/// This exists because a `git worktree` is a different path, so the parent
/// checkout's entry cannot cover it. For Burin-created trees, the directory
/// does not exist until Burin makes it (bc#6598); for user-created trees, the
/// open boundary discovers it (bc#6604). Without this, the
/// bc#6497 isolation pivot relocates the agent into a tree where every write,
/// command, and network call is denied: the isolation works and the work
/// becomes impossible.
///
/// Deliberately **not** inheritance. Three properties keep it narrow:
///
/// 1. **The parent must actually be trusted.** Deriving from an untrusted root
///    would manufacture trust that never existed, so this refuses and says so
///    rather than granting.
/// 2. **An existing entry always wins**, at any level. A user who revoked this
///    path keeps that answer even if Burin creates the same path again;
///    otherwise "revocable" would mean "revocable until the next run".
/// 3. **The grant is recorded, not implied.** It is a normal ledger entry, so
///    `permissions trust --show` lists it and `--forget` removes it, and it
///    carries provenance saying which root and which operation produced it.
///
/// Returns the outcome either way; a refusal is not an error, because the
/// caller's job (creating the worktree) succeeded and the caller needs to be
/// able to report that the agent will land somewhere read-only.
pub fn record_derived_workspace_trust(
    project_root: &str,
    derived: DerivedTrust<'_>,
    now_iso: &str,
) -> Result<Value> {
    record_derived_workspace_trust_at(&workspace_trust_path(), project_root, derived, now_iso)
}

/// Check the parent and existing decision inside the write transaction.
pub fn record_derived_workspace_trust_at(
    path: &Path,
    project_root: &str,
    derived: DerivedTrust<'_>,
    now_iso: &str,
) -> Result<Value> {
    let id = workspace_trust_id(project_root);
    let normalized = normalized_project_root(project_root);
    let parent_normalized = normalized_project_root(derived.parent_root);

    let refusal = |reason: &str| {
        Ok(json!({
            "granted": false,
            "reason": reason,
            "path": path.to_string_lossy(),
            "projectRoot": normalized,
            "parentRoot": parent_normalized,
            "operation": derived.operation,
        }))
    };

    update_trust_ledger(path, |ledger| {
        let entries = trust_entries_mut(ledger);
        if covers_only_itself(derived.parent_root) {
            return refusal("trust in the parent covers only that folder");
        }
        if trust_entry_for_root(entries, derived.parent_root)
            .is_none_or(|entry| entry.get("trustLevel").and_then(Value::as_str) != Some("trusted"))
        {
            return refusal("parent workspace is not trusted");
        }
        let identity = workspace_trust_identity(project_root);
        if let Some(existing) = entries
            .iter()
            .find(|entry| matches_workspace(entry, &identity))
        {
            let mut out = refusal("workspace already has a recorded trust decision")?;
            out["entry"] = existing.clone();
            return Ok(out);
        }

        let mut entry = trust_entry(&id, &normalized, "trusted", now_iso, now_iso);
        entry["derivedFrom"] = json!({
            "path": parent_normalized,
            "id": workspace_trust_id(derived.parent_root),
            "operation": derived.operation,
        });
        entries.push(entry.clone());
        Ok(json!({
            "granted": true,
            "path": path.to_string_lossy(),
            "projectRoot": normalized,
            "parentRoot": parent_normalized,
            "operation": derived.operation,
            "entry": entry,
        }))
    })
}

/// Every recorded decision, newest schema shape, sorted by path for a stable
/// listing.
pub fn list_workspace_trust() -> Value {
    list_workspace_trust_at(&workspace_trust_path())
}

pub fn list_workspace_trust_at(path: &Path) -> Value {
    let mut entries = read_trust_ledger(path)
        .get("entries")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    entries.sort_by(|left, right| {
        left.get("path")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .cmp(
                right
                    .get("path")
                    .and_then(Value::as_str)
                    .unwrap_or_default(),
            )
    });
    json!({ "path": path.to_string_lossy(), "entries": entries })
}

pub fn trust_entry(id: &str, path: &str, level: &str, created_at: &str, updated_at: &str) -> Value {
    json!({
        "id": id,
        "path": path,
        "trustLevel": level,
        "createdAt": created_at,
        "updatedAt": updated_at,
    })
}

pub fn read_trust_ledger(path: &Path) -> Value {
    read_trust_ledger_for_update(path)
        .ok()
        .unwrap_or_else(|| json!({ "version": 1, "entries": [] }))
}

fn read_trust_ledger_for_update(path: &Path) -> Result<Value> {
    let text = match burin_tui_durable_file::read_to_string(path) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Ok(json!({ "version": 1, "entries": [] }));
        }
        Err(error) => return Err(anyhow!("could not read {}: {error}", path.display())),
    };
    let value: Value = serde_json::from_str(&text)
        .map_err(|error| anyhow!("could not decode {}: {error}", path.display()))?;
    if !value.is_object() || !value.get("entries").is_some_and(Value::is_array) {
        return Err(anyhow!(
            "invalid workspace trust ledger at {}",
            path.display()
        ));
    }
    Ok(value)
}

pub fn update_trust_ledger<T>(
    path: &Path,
    mutate: impl FnOnce(&mut Value) -> Result<T>,
) -> Result<T> {
    if let Some(parent) = path
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
    {
        burin_tui_durable_file::create_private_dir_all(parent)?;
    }
    let _lock = crate::config_file::lock_document(path)?;
    let mut ledger = read_trust_ledger_for_update(path)?;
    let before = ledger.clone();
    let result = mutate(&mut ledger)?;
    if ledger != before {
        write_trust_ledger(path, &ledger)?;
    }
    Ok(result)
}

pub fn trust_entries_mut(ledger: &mut Value) -> &mut Vec<Value> {
    ledger
        .as_object_mut()
        .expect("trust ledger is an object")
        .entry("entries")
        .or_insert_with(|| Value::Array(Vec::new()))
        .as_array_mut()
        .expect("trust ledger entries is an array")
}

/// Publish owner-only, including when replacing a less restrictive old file.
fn write_trust_ledger(path: &Path, ledger: &Value) -> Result<()> {
    let text = serde_json::to_string_pretty(ledger)?;
    burin_tui_durable_file::replace_private(path, text.as_bytes())?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_env::EnvGuard;
    use crate::workspace_authority::WORKSPACE_AUTHORITY_ENV;

    const NOW: &str = "2027-01-01T00:00:00Z";

    /// A watch on a folder that `ledger` trusts. A watch reads this process's
    /// authority, so the guard keeps other tests from changing it meanwhile.
    fn watched(temp: &Path) -> (PathBuf, String, TrustWatch, EnvGuard) {
        let environment = EnvGuard::new(&[WORKSPACE_AUTHORITY_ENV]);
        let ledger = temp.join("workspace-trust.json");
        let root = temp.join("project").to_string_lossy().into_owned();
        std::fs::create_dir(&root).unwrap();
        record_workspace_trust_at(&ledger, &root, TrustDecision::Trust, NOW).unwrap();
        let watch = TrustWatch {
            project_root: root.clone(),
            trusted: Some(true),
            unreadable_since: None,
            privacy: None,
            privacy_unreadable_since: None,
        };
        (ledger, root, watch, environment)
    }

    #[test]
    fn losing_trust_is_noticed_once_however_it_goes() {
        for how in ["distrust", "forget", "file removed"] {
            let temp = tempfile::tempdir().unwrap();
            let (ledger, root, mut watch, _environment) = watched(temp.path());
            let start = Instant::now();
            assert!(!watch.taken_away_at(&ledger, start), "{how}");

            match how {
                "distrust" => {
                    record_workspace_trust_at(&ledger, &root, TrustDecision::Distrust, NOW)
                        .unwrap();
                }
                "forget" => {
                    record_workspace_trust_at(&ledger, &root, TrustDecision::Forget, NOW).unwrap();
                }
                _ => std::fs::remove_file(&ledger).unwrap(),
            }

            assert!(watch.taken_away_at(&ledger, start), "{how}");
            assert!(!watch.taken_away_at(&ledger, start), "{how}");
        }
    }

    /// A made-up home with a trusted repository of its own around the projects.
    #[test]
    fn trust_in_home_does_not_reach_a_linked_worktree() {
        let _testing = crate::test_env::EnvGuard::new(&["HOME", "BURIN_HOME"]);
        let outside = tempfile::tempdir().unwrap();
        let home = outside.path().join("home");
        let (repository, worktree) = (home.join("work/demo"), home.join("trees/demo"));
        for folder in [&repository, &worktree] {
            std::fs::create_dir_all(folder).unwrap();
        }
        _testing.set("HOME", &home);
        _testing.set("BURIN_HOME", home.join(".burin"));
        let ledger = outside.path().join("workspace-trust.json");
        let now = "2026-01-01T00:00:00Z";
        for (parent, granted) in [(&home, false), (&repository, true)] {
            let parent = parent.to_string_lossy();
            record_workspace_trust_at(&ledger, &parent, TrustDecision::Trust, now).unwrap();
            let derived = DerivedTrust {
                parent_root: &parent,
                operation: "git-worktree-open",
            };
            let worktree = worktree.to_string_lossy();
            let outcome =
                record_derived_workspace_trust_at(&ledger, &worktree, derived, now).unwrap();
            assert_eq!(outcome["granted"], json!(granted), "{parent}");
            let level = workspace_trust_level_at(&worktree, &ledger);
            assert_eq!(level == Some(TrustLevel::Trusted), granted, "{parent}");
        }
        // An answer already taken from home no longer counts, and stays saved.
        let saved = std::fs::read_to_string(&ledger).unwrap();
        let canonical = |path: &Path| normalized_project_root(&path.to_string_lossy());
        let (from, to) = (canonical(&repository), canonical(&home));
        let mut entries: Value = serde_json::from_str(&saved).unwrap();
        for entry in entries["entries"].as_array_mut().unwrap() {
            if entry["derivedFrom"]["path"] == json!(from) {
                entry["derivedFrom"]["path"] = json!(to);
                entry["derivedFrom"]["id"] = json!(workspace_trust_id(&to));
            }
        }
        std::fs::write(&ledger, entries.to_string()).unwrap();
        assert_eq!(
            workspace_trust_level_at(&worktree.to_string_lossy(), &ledger),
            None
        );
        assert_eq!(
            workspace_trust_level_at(&home.to_string_lossy(), &ledger),
            Some(TrustLevel::Trusted)
        );
    }

    #[test]
    fn other_changes_stop_nothing() {
        let temp = tempfile::tempdir().unwrap();
        let (ledger, root, mut watch, _environment) = watched(temp.path());
        let other = temp.path().join("other").to_string_lossy().into_owned();
        let start = Instant::now();

        record_workspace_trust_at(&ledger, &other, TrustDecision::Distrust, NOW).unwrap();
        assert!(!watch.taken_away_at(&ledger, start), "another folder");

        // Trust that arrives during a reply does not stop it either.
        watch.trusted = Some(false);
        record_workspace_trust_at(&ledger, &root, TrustDecision::Trust, NOW).unwrap();
        assert!(!watch.taken_away_at(&ledger, start), "trust gained");
    }

    #[test]
    fn a_half_written_ledger_gets_a_moment_to_become_readable() {
        let temp = tempfile::tempdir().unwrap();
        let (ledger, _, mut watch, _environment) = watched(temp.path());
        let whole = std::fs::read(&ledger).unwrap();
        let start = Instant::now();
        let late = start + UNREADABLE_LEDGER_GRACE;

        std::fs::write(&ledger, &whole[..whole.len() / 2]).unwrap();
        assert!(!watch.taken_away_at(&ledger, start));
        std::fs::write(&ledger, &whole).unwrap();
        assert!(!watch.taken_away_at(&ledger, late), "readable again");

        std::fs::write(&ledger, "").unwrap();
        assert!(!watch.taken_away_at(&ledger, late), "the wait starts anew");
        assert!(watch.taken_away_at(&ledger, late + UNREADABLE_LEDGER_GRACE));
    }

    #[test]
    fn a_tighter_privacy_limit_is_reported_once_and_a_looser_one_never() {
        use crate::privacy_profile::InferenceReach::{self, *};
        let limit = |inference_reach: InferenceReach, allow_training_discounts| PrivacyProfile {
            inference_reach,
            allow_training_discounts,
        };
        let now = Instant::now();
        let watching = |started| TrustWatch::new("/unused", false, Some(started));
        for (started, saved, stops) in [
            (limit(AnyHosted, true), Some(limit(AnyHosted, true)), false),
            (limit(AnyHosted, true), Some(limit(LocalOnly, true)), true),
            (
                limit(AnyHosted, true),
                Some(limit(HostedOpenWeight, true)),
                true,
            ),
            (limit(AnyHosted, true), Some(limit(AnyHosted, false)), true),
            (
                limit(HostedOpenWeight, true),
                Some(limit(AnyHosted, false)),
                true,
            ),
            (limit(AnyHosted, false), None, true),
            (limit(LocalOnly, false), None, false),
            (limit(LocalOnly, false), Some(limit(AnyHosted, true)), false),
        ] {
            let mut watch = watching(started.clone());
            let what = format!("{started:?} then {saved:?}");
            assert_eq!(
                watch.privacy_tightened(Ok(saved.clone()), now),
                stops,
                "{what}"
            );
            assert!(!watch.privacy_tightened(Ok(saved), now), "{what}");
        }

        let late = now + UNREADABLE_LEDGER_GRACE;
        let mut watch = watching(limit(AnyHosted, false));
        assert!(!watch.privacy_tightened(Err(InvalidPrivacyProfile), now));
        assert!(!watch.privacy_tightened(Ok(Some(limit(AnyHosted, false))), late));
        assert!(!watch.privacy_tightened(Err(InvalidPrivacyProfile), late));
        assert!(watch.privacy_tightened(Err(InvalidPrivacyProfile), late + UNREADABLE_LEDGER_GRACE));
    }

    #[test]
    fn trust_for_this_run_does_not_follow_the_ledger() {
        let temp = tempfile::tempdir().unwrap();
        let (ledger, root, mut watch, _environment) = watched(temp.path());
        declare_trusted_for_run(&root);

        record_workspace_trust_at(&ledger, &root, TrustDecision::Distrust, NOW).unwrap();

        assert!(!watch.taken_away_at(&ledger, Instant::now()));
    }
}
