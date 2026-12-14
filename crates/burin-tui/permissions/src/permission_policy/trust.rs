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
    user_path_override_allowed()
}

/// `~/.burin/workspace-trust.json`, honoring the test-only override env.
pub fn workspace_trust_path() -> PathBuf {
    if let Ok(override_path) = std::env::var("BURIN_WORKSPACE_TRUST_PATH") {
        if !override_path.is_empty() && workspace_trust_path_override_allowed() {
            return absolutize(&override_path);
        }
    }
    burin_home().join("workspace-trust.json")
}

fn normalized_project_root(project_root: &str) -> String {
    let resolved = absolutize(project_root);
    std::fs::canonicalize(&resolved)
        .unwrap_or(resolved)
        .to_string_lossy()
        .into_owned()
}

fn workspace_trust_id(project_root: &str) -> String {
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

fn trust_entry_for_root<'a>(entries: &'a [Value], project_root: &str) -> Option<&'a Value> {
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
    Ok(Some(identity))
}

pub fn workspace_trust_record_at(ledger_path: &Path, project_root: &str) -> Option<Value> {
    let ledger = read_trust_ledger(ledger_path);
    trust_entry_for_root(ledger.get("entries")?.as_array()?, project_root).cloned()
}

fn workspace_trust_level(project_root: &str) -> Option<TrustLevel> {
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
fn linked_worktree_parent(project_root: &str) -> Option<String> {
    let root = std::fs::canonicalize(project_root).ok()?;
    let git = |args: &[&str]| {
        let output = burin_tui_util::repo_command::repo_command("git")
            .arg("-C")
            .arg(&root)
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
    if !burin_tui_util::permissions_config::inherit_worktree_trust()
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

fn workspace_trust_level_at(project_root: &str, ledger_path: &Path) -> Option<TrustLevel> {
    let entry = workspace_trust_record_at(ledger_path, project_root)?;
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
    let provisioned = burin_tui_util::workspace_mode::default_assistant_workspace_root()?;
    let provisioned = normalized_project_root(&provisioned.to_string_lossy());
    (normalized_project_root(project_root) == provisioned).then_some(TrustLevel::Trusted)
}

fn effective_workspace_trust(project_root: &str, explicit: Option<TrustLevel>) -> TrustLevel {
    effective_workspace_trust_at(project_root, explicit, &workspace_trust_path())
}

fn effective_workspace_trust_at(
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

fn trust_entry(id: &str, path: &str, level: &str, created_at: &str, updated_at: &str) -> Value {
    json!({
        "id": id,
        "path": path,
        "trustLevel": level,
        "createdAt": created_at,
        "updatedAt": updated_at,
    })
}

fn read_trust_ledger(path: &Path) -> Value {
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

fn update_trust_ledger<T>(path: &Path, mutate: impl FnOnce(&mut Value) -> Result<T>) -> Result<T> {
    if let Some(parent) = path
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
    {
        burin_tui_durable_file::create_private_dir_all(parent)?;
    }
    let _lock = burin_tui_util::config_file::lock_document(path)?;
    let mut ledger = read_trust_ledger_for_update(path)?;
    let before = ledger.clone();
    let result = mutate(&mut ledger)?;
    if ledger != before {
        write_trust_ledger(path, &ledger)?;
    }
    Ok(result)
}

fn trust_entries_mut(ledger: &mut Value) -> &mut Vec<Value> {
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
mod workspace_trust_tests {
    use super::*;
    use burin_tui_util::test_env::EnvGuard;
    use tempfile::TempDir;

    #[cfg(unix)]
    #[test]
    fn legacy_alias_grant_keeps_the_first_run_confirmation_pending() {
        let _lock = crate::test_env_lock();
        let (env, ledger) = TrustEnv::new();
        let root = env._home.path().join("folder");
        let alias = env._home.path().join("folder-alias");
        std::fs::create_dir(&root).unwrap();
        std::os::unix::fs::symlink(&root, &alias).unwrap();
        let root = root.to_str().unwrap();
        let alias = alias.to_str().unwrap();
        let legacy_id = format!("sha256:{}", sha256_hex(alias.as_bytes()));
        std::fs::write(
            &ledger,
            json!({"version": 1, "entries": [
                trust_entry(&legacy_id, alias, "trusted", "old", "old")
            ]})
            .to_string(),
        )
        .unwrap();
        assert!(crate::local::workspace_is_untrusted_read_only(root));
        assert!(crate::local::workspace_trust_pending(root));
        record_workspace_trust(root, TrustDecision::Trust, "new").unwrap();
        assert!(!crate::local::workspace_is_untrusted_read_only(root));
        assert!(!crate::local::workspace_trust_pending(root));
    }

    #[cfg(unix)]
    #[test]
    fn legacy_alias_revocation_survives_canonical_lookup_and_explicit_updates() {
        let home = TempDir::new().unwrap();
        let parent = home.path().join("parent");
        let child = home.path().join("child");
        let alias = home.path().join("child-alias");
        std::fs::create_dir(&parent).unwrap();
        std::fs::create_dir(&child).unwrap();
        std::os::unix::fs::symlink(&child, &alias).unwrap();
        let parent = parent.to_str().unwrap();
        let child = child.to_str().unwrap();
        let alias = alias.to_str().unwrap();
        let path = home.path().join("trust.json");
        let id = workspace_trust_id(child);
        let normalized = normalized_project_root(child);
        assert_eq!(workspace_trust_id(alias), id);
        let legacy_id = format!("sha256:{}", sha256_hex(alias.as_bytes()));
        assert_ne!(legacy_id, id);
        let legacy = json!({"id": legacy_id, "path": alias, "trustLevel": "untrusted",
            "createdAt": "old", "updatedAt": "old", "futureRestriction": "retain"});
        std::fs::write(
            &path,
            json!({"version": 1, "entries": [
                trust_entry(&workspace_trust_id(parent), parent, "trusted", "old", "old"),
                legacy,
                trust_entry(&id, &normalized, "trusted", "old", "old")
            ]})
            .to_string(),
        )
        .unwrap();
        assert_eq!(
            workspace_trust_level_at(child, &path),
            Some(TrustLevel::Untrusted)
        );
        assert_eq!(
            workspace_trust_level_at(alias, &path),
            Some(TrustLevel::Untrusted)
        );
        let derived = record_derived_workspace_trust_at(
            &path,
            child,
            DerivedTrust {
                parent_root: parent,
                operation: "git-worktree-open",
            },
            "new",
        )
        .unwrap();
        assert_eq!(derived["granted"], false);

        record_workspace_trust_at(&path, alias, TrustDecision::Trust, "new").unwrap();
        assert_eq!(
            workspace_trust_level_at(child, &path),
            Some(TrustLevel::Trusted)
        );
        let saved = read_trust_ledger(&path);
        assert_eq!(saved["entries"].as_array().unwrap().len(), 3);
        assert_eq!(saved["entries"][1]["futureRestriction"], "retain");
        assert_eq!(saved["entries"][1]["createdAt"], "old");
        assert_eq!(saved["entries"][1]["trustLevel"], "trusted");
        record_workspace_trust_at(&path, child, TrustDecision::Distrust, "later").unwrap();
        assert_eq!(
            workspace_trust_level_at(alias, &path),
            Some(TrustLevel::Untrusted)
        );
        record_workspace_trust_at(&path, alias, TrustDecision::Forget, "last").unwrap();
        assert_eq!(workspace_trust_level_at(child, &path), None);
        assert_eq!(
            read_trust_ledger(&path)["entries"]
                .as_array()
                .unwrap()
                .len(),
            1
        );
    }

    #[cfg(unix)]
    #[test]
    fn legacy_derived_alias_preserves_the_parent_restriction_source() {
        let home = TempDir::new().unwrap();
        let parent = home.path().join("parent");
        let child = home.path().join("child");
        let parent_alias = home.path().join("parent-alias");
        let child_alias = home.path().join("child-alias");
        std::fs::create_dir(&parent).unwrap();
        std::fs::create_dir(&child).unwrap();
        std::os::unix::fs::symlink(&parent, &parent_alias).unwrap();
        std::os::unix::fs::symlink(&child, &child_alias).unwrap();
        let legacy_id =
            |path: &Path| format!("sha256:{}", sha256_hex(path.to_str().unwrap().as_bytes()));
        let path = home.path().join("trust.json");
        let mut entry = trust_entry(
            &legacy_id(&child_alias),
            child_alias.to_str().unwrap(),
            "trusted",
            "old",
            "old",
        );
        entry["derivedFrom"] = json!({"id": legacy_id(&parent_alias), "path": parent_alias,
            "operation": "git-worktree-open", "futureSource": "retain"});
        std::fs::write(
            &path,
            json!({"version": 1, "entries": [entry.clone()]}).to_string(),
        )
        .unwrap();
        assert_eq!(
            workspace_trust_level_at(child.to_str().unwrap(), &path),
            None
        );
        let original = std::fs::read(&path).unwrap();
        assert!(record_workspace_trust_at(
            &path,
            child.to_str().unwrap(),
            TrustDecision::Trust,
            "new"
        )
        .is_err());
        assert_eq!(std::fs::read(&path).unwrap(), original);
        // A canonical parent id identifies the source independently of its alias.
        entry["derivedFrom"]["id"] = json!(workspace_trust_id(parent.to_str().unwrap()));
        std::fs::write(&path, json!({"version": 1, "entries": [entry]}).to_string()).unwrap();
        record_workspace_trust_at(&path, child.to_str().unwrap(), TrustDecision::Trust, "new")
            .unwrap();
        let other_parent = home.path().join("other-parent");
        std::fs::create_dir(&other_parent).unwrap();
        std::fs::remove_file(&parent_alias).unwrap();
        std::os::unix::fs::symlink(&other_parent, &parent_alias).unwrap();
        assert_eq!(
            inherited_policy_parent_at(child.to_str().unwrap(), &path),
            Some(normalized_project_root(parent.to_str().unwrap()))
        );
        entry = workspace_trust_record_at(&path, child.to_str().unwrap()).unwrap();
        assert_eq!(entry["derivedFrom"]["futureSource"], "retain");
        assert_eq!(
            entry["derivedFrom"]["path"],
            normalized_project_root(parent.to_str().unwrap())
        );
        entry["derivedFrom"]["id"] = json!("sha256:not-the-parent");
        std::fs::write(&path, json!({"version": 1, "entries": [entry]}).to_string()).unwrap();
        assert_eq!(
            inherited_policy_parent_at(child.to_str().unwrap(), &path),
            None
        );
    }

    #[test]
    fn trust_mutation_retains_the_shared_document_lock() {
        let home = TempDir::new().unwrap();
        let path = home.path().join("trust.json");
        update_trust_ledger(&path, |ledger| {
            let competing = std::fs::OpenOptions::new()
                .read(true)
                .write(true)
                .open(burin_tui_util::config_file::lock_path(&path))?;
            assert!(matches!(
                competing.try_lock(),
                Err(std::fs::TryLockError::WouldBlock)
            ));
            ledger["entries"] = json!([{"id": "observed", "trustLevel": "untrusted"}]);
            Ok(())
        })
        .unwrap();
        let competing = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(burin_tui_util::config_file::lock_path(&path))
            .unwrap();
        competing.try_lock().unwrap();
        assert_eq!(read_trust_ledger(&path)["entries"][0]["id"], "observed");
    }

    #[test]
    fn trust_update_preserves_unknown_fields_and_refuses_malformed_prior_data() {
        let home = TempDir::new().unwrap();
        let path = home.path().join("trust.json");
        let root = home.path().join("folder").to_string_lossy().into_owned();
        let id = workspace_trust_id(&root);
        let original = json!({
            "version": 1,
            "futurePolicy": {"revision": 7},
            "entries": [{"id": id, "path": root, "trustLevel": "trusted",
                "createdAt": "original", "updatedAt": "original", "futureRestriction": "retain"}]
        });
        std::fs::write(&path, original.to_string()).unwrap();
        record_workspace_trust_at(&path, &root, TrustDecision::Distrust, "updated").unwrap();
        let saved = read_trust_ledger(&path);
        assert_eq!(saved["futurePolicy"], original["futurePolicy"]);
        assert_eq!(saved["entries"][0]["futureRestriction"], "retain");
        assert_eq!(saved["entries"][0]["createdAt"], "original");
        assert_eq!(saved["entries"][0]["trustLevel"], "untrusted");

        std::fs::write(&path, "broken trust ledger\n").unwrap();
        assert!(record_workspace_trust_at(&path, &root, TrustDecision::Trust, "later").is_err());
        assert_eq!(
            std::fs::read_to_string(&path).unwrap(),
            "broken trust ledger\n"
        );
    }

    /// Point the ledger at a scratch file. The real `~/.burin` must never be
    /// read or written by a test: this machine's own policy is a blanket allow,
    /// so a leak would make every assertion below pass for the wrong reason.
    pub(super) struct TrustEnv {
        _home: TempDir,
        _guard: EnvGuard,
    }

    impl TrustEnv {
        pub(super) fn new() -> (Self, PathBuf) {
            let home = TempDir::new().expect("temp home");
            let guard = EnvGuard::new(&[
                "BURIN_WORKSPACE_TRUST_PATH",
                "BURIN_TESTING",
                "BURIN_HOME",
                "BURIN_PERMISSION_POLICY_USER_PATH",
                burin_tui_util::workspace_authority::WORKSPACE_AUTHORITY_ENV,
                "GIT_DIR",
                "GIT_WORK_TREE",
                "GIT_COMMON_DIR",
            ]);
            let ledger = home.path().join("workspace-trust.json");
            guard.set("BURIN_TESTING", "1");
            guard.set("BURIN_WORKSPACE_TRUST_PATH", &ledger);
            guard.set("BURIN_HOME", home.path());
            (
                Self {
                    _home: home,
                    _guard: guard,
                },
                ledger,
            )
        }
    }

    fn entries(ledger: &Path) -> Vec<Value> {
        let text = std::fs::read_to_string(ledger).expect("read ledger");
        serde_json::from_str::<Value>(&text).expect("ledger json")["entries"]
            .as_array()
            .expect("entries")
            .clone()
    }

    #[test]
    fn a_recorded_decision_moves_the_effective_trust_answer() {
        let _lock = crate::test_env_lock();
        let (_env, ledger) = TrustEnv::new();
        let project = TempDir::new().expect("temp project");
        let root = project.path().to_string_lossy().into_owned();

        assert_eq!(
            effective_workspace_trust(&root, None),
            TrustLevel::Untrusted
        );

        record_workspace_trust(&root, TrustDecision::Trust, "2026-01-01T00:00:00.000Z")
            .expect("trust");
        assert_eq!(effective_workspace_trust(&root, None), TrustLevel::Trusted);

        record_workspace_trust(&root, TrustDecision::Distrust, "2026-01-02T00:00:00.000Z")
            .expect("distrust");
        assert_eq!(
            effective_workspace_trust(&root, None),
            TrustLevel::Untrusted
        );

        record_workspace_trust(&root, TrustDecision::Forget, "2026-01-03T00:00:00.000Z")
            .expect("forget");
        assert!(
            entries(&ledger).is_empty(),
            "forget must remove the entry, not record `untrusted`"
        );
    }

    /// The ledger is shared with the macOS IDE's `WorkspaceTrustStore`, which
    /// decodes a fixed record shape. An extra or renamed key here is a
    /// cross-surface break that no Rust-only test would otherwise see.
    #[test]
    fn a_written_entry_carries_exactly_the_fields_the_ide_store_decodes() {
        let _lock = crate::test_env_lock();
        let (_env, ledger) = TrustEnv::new();
        let project = TempDir::new().expect("temp project");
        let root = project.path().to_string_lossy().into_owned();

        record_workspace_trust(&root, TrustDecision::Trust, "2026-01-01T00:00:00.000Z")
            .expect("trust");

        let written = entries(&ledger);
        assert_eq!(written.len(), 1);
        let mut keys: Vec<&str> = written[0]
            .as_object()
            .expect("entry object")
            .keys()
            .map(String::as_str)
            .collect();
        keys.sort_unstable();
        assert_eq!(keys, ["createdAt", "id", "path", "trustLevel", "updatedAt"]);
        assert_eq!(written[0]["trustLevel"], "trusted");
        assert_eq!(written[0]["id"], workspace_trust_id(&root));
    }

    #[test]
    fn updating_a_decision_keeps_its_original_timestamp() {
        let _lock = crate::test_env_lock();
        let (_env, ledger) = TrustEnv::new();
        let project = TempDir::new().expect("temp project");
        let root = project.path().to_string_lossy().into_owned();

        record_workspace_trust(&root, TrustDecision::Trust, "2026-01-01T00:00:00.000Z")
            .expect("trust");
        record_workspace_trust(&root, TrustDecision::Distrust, "2026-06-01T00:00:00.000Z")
            .expect("distrust");

        let written = entries(&ledger);
        assert_eq!(written.len(), 1, "one root must not accumulate entries");
        assert_eq!(written[0]["createdAt"], "2026-01-01T00:00:00.000Z");
        assert_eq!(written[0]["updatedAt"], "2026-06-01T00:00:00.000Z");
    }

    /// The file decides whether a folder may run commands and reach the network.
    #[cfg(unix)]
    #[test]
    fn the_ledger_is_written_owner_only() {
        use std::os::unix::fs::PermissionsExt;

        let _lock = crate::test_env_lock();
        let (_env, ledger) = TrustEnv::new();
        let project = TempDir::new().expect("temp project");

        // Pre-create it world-readable: `OpenOptions::mode` applies only on
        // creation, so this is the case a create-only guard would miss.
        std::fs::write(&ledger, r#"{"version":1,"entries":[]}"#).expect("seed ledger");
        std::fs::set_permissions(&ledger, std::fs::Permissions::from_mode(0o644))
            .expect("loosen mode");

        record_workspace_trust(
            &project.path().to_string_lossy(),
            TrustDecision::Trust,
            "2026-01-01T00:00:00.000Z",
        )
        .expect("trust");

        let mode = std::fs::metadata(&ledger)
            .expect("stat")
            .permissions()
            .mode();
        assert_eq!(
            mode & 0o777,
            0o600,
            "trust ledger must not be readable by others"
        );
    }

    // ---- derived trust (bc#6598) -------------------------------------------

    const ISO: &str = "2026-02-01T00:00:00.000Z";

    #[cfg(unix)]
    #[test]
    fn discovery_withholds_host_credentials_and_still_records_real_git_trust() {
        use std::os::unix::fs::PermissionsExt;

        let _lock = crate::test_env_lock();
        let (_env, ledger) = TrustEnv::new();
        let dirs = TempDir::new().unwrap();
        let parent = dirs.path().join("checkout");
        let child = dirs.path().join("feature");
        std::fs::create_dir(&parent).unwrap();
        git(&parent, &["init"]);
        git(
            &parent,
            &[
                "-c",
                "user.name=Test",
                "-c",
                "user.email=test@example.invalid",
                "commit",
                "--allow-empty",
                "-m",
                "seed",
            ],
        );
        git(
            &parent,
            &["worktree", "add", "--detach", child.to_str().unwrap()],
        );
        record_workspace_trust(parent.to_str().unwrap(), TrustDecision::Trust, ISO).unwrap();

        let observer = dirs.path().join("git");
        std::fs::write(&observer, r#"#!/bin/sh
if [ -n "${OPENAI_API_KEY+x}${HARN_SECRET_BURIN_PROVIDER_AUTH_OPENAI_API_KEY+x}" ]; then
    exit 91
fi
printf 'observed\n' >> "$BURIN_GIT_TRUST_PROBE"
exec /usr/bin/git "$@"
"#).unwrap();
        std::fs::set_permissions(&observer, std::fs::Permissions::from_mode(0o700)).unwrap();
        let report = dirs.path().join("observations");
        let guard = EnvGuard::new(&[
            "PATH",
            "OPENAI_API_KEY",
            "HARN_SECRET_BURIN_PROVIDER_AUTH_OPENAI_API_KEY",
            "BURIN_GIT_TRUST_PROBE",
        ]);
        guard.set("PATH", dirs.path());
        guard.set("OPENAI_API_KEY", "synthetic-provider");
        guard.set(
            "HARN_SECRET_BURIN_PROVIDER_AUTH_OPENAI_API_KEY",
            "synthetic-payload",
        );
        guard.set("BURIN_GIT_TRUST_PROBE", &report);
        assert_eq!(
            std::process::Command::new("git").status().unwrap().code(),
            Some(91),
        );
        assert!(
            !report.exists(),
            "negative control must reject the raw child"
        );

        let result = record_discovered_worktree_trust(child.to_str().unwrap(), ISO)
            .unwrap()
            .expect("real linked worktree discovered");
        assert_eq!(result["granted"], true);
        assert_eq!(
            effective_workspace_trust(child.to_str().unwrap(), None),
            TrustLevel::Trusted
        );
        assert_eq!(entries(&ledger).len(), 2);
        assert_eq!(std::fs::read_to_string(report).unwrap().lines().count(), 2);
    }

    fn derived(parent: &str) -> DerivedTrust<'_> {
        DerivedTrust {
            parent_root: parent,
            operation: "peer_coordination_isolation_worktree",
        }
    }

    fn git(root: &Path, args: &[&str]) {
        // A person's signing config names a key the agent sandbox cannot read.
        let output = std::process::Command::new("git")
            .arg("-C")
            .arg(root)
            .args(["-c", "commit.gpgsign=false"])
            .args(args)
            .output()
            .expect("git available");
        assert!(
            output.status.success(),
            "git {:?}: {}",
            args,
            String::from_utf8_lossy(&output.stderr)
        );
    }

    #[test]
    fn user_created_worktree_discovery_records_once_and_respects_revocation() {
        let _lock = crate::test_env_lock();
        let (_env, ledger) = TrustEnv::new();
        let dirs = TempDir::new().expect("temp dirs");
        let parent = dirs.path().join("checkout");
        let child = dirs.path().join("feature");
        let sibling = dirs.path().join("feature-looking-sibling");
        std::fs::create_dir(&parent).expect("parent");
        std::fs::create_dir(&sibling).expect("sibling");
        git(&parent, &["init"]);
        git(
            &parent,
            &[
                "-c",
                "user.name=Test",
                "-c",
                "user.email=test@example.invalid",
                "commit",
                "--allow-empty",
                "-m",
                "seed",
            ],
        );
        git(
            &parent,
            &["worktree", "add", "-b", "feature", child.to_str().unwrap()],
        );

        assert_eq!(
            effective_workspace_trust(child.to_str().unwrap(), None),
            TrustLevel::Untrusted
        );
        assert!(
            record_discovered_worktree_trust(sibling.to_str().unwrap(), ISO)
                .unwrap()
                .is_none()
        );
        assert!(
            record_discovered_worktree_trust(child.to_str().unwrap(), ISO)
                .unwrap()
                .is_some()
        );
        assert_eq!(
            effective_workspace_trust(child.to_str().unwrap(), None),
            TrustLevel::Untrusted,
            "an untrusted parent must not grant anything"
        );

        record_workspace_trust(parent.to_str().unwrap(), TrustDecision::Trust, ISO).unwrap();
        let result = record_discovered_worktree_trust(child.to_str().unwrap(), ISO)
            .unwrap()
            .unwrap();
        assert_eq!(result["granted"], true);
        assert_eq!(
            result["entry"]["derivedFrom"]["operation"],
            "git-worktree-open"
        );
        assert_eq!(
            effective_workspace_trust(child.to_str().unwrap(), None),
            TrustLevel::Trusted
        );
        assert!(!crate::local::workspace_is_untrusted_read_only(
            child.to_str().unwrap()
        ));
        assert!(
            record_discovered_worktree_trust(child.to_str().unwrap(), ISO)
                .unwrap()
                .is_none()
        );
        assert_eq!(entries(&ledger).len(), 2);

        let parent_policy = workspace_policy_path(parent.to_str().unwrap());
        std::fs::create_dir_all(parent_policy.parent().unwrap()).unwrap();
        std::fs::write(
            &parent_policy,
            r#"{"version":1,"rules":[{"id":"parent-deny","action":"deny","match":{"tool":"edit"}},{"id":"parent-allow","action":"allow","match":{"tool":"run"}}],"repeat_action":"deny","repeat_limit":2}"#,
        )
        .unwrap();
        let effective = build_effective_policy(child.to_str().unwrap(), ApprovalMode::Auto, None);
        assert!(effective.rules.iter().any(|rule| rule.id == "parent-deny"));
        assert!(!effective.rules.iter().any(|rule| rule.id == "parent-allow"));
        let child_policy = workspace_policy_path(child.to_str().unwrap());
        std::fs::create_dir_all(child_policy.parent().unwrap()).unwrap();
        std::fs::write(
            &child_policy,
            r#"{"version":1,"rules":[{"id":"child-ask","action":"ask","match":{"tool":"edit"}}],"repeat_action":"ask","repeat_limit":5}"#,
        )
        .unwrap();
        let local = build_effective_policy(child.to_str().unwrap(), ApprovalMode::Auto, None);
        assert!(local.rules.iter().any(|rule| rule.id == "child-ask"));
        assert!(local.rules.iter().any(|rule| rule.id == "parent-deny"));
        assert_eq!(local.repeat_action, Some(Action::Deny));
        assert_eq!(local.repeat_limit, Some(2));

        record_workspace_trust(child.to_str().unwrap(), TrustDecision::Distrust, ISO).unwrap();
        assert!(
            record_discovered_worktree_trust(child.to_str().unwrap(), ISO)
                .unwrap()
                .is_none()
        );
        assert_eq!(
            effective_workspace_trust(child.to_str().unwrap(), None),
            TrustLevel::Untrusted
        );
        assert!(crate::local::workspace_is_untrusted_read_only(
            child.to_str().unwrap()
        ));
        let revoked = entries(&ledger)
            .into_iter()
            .find(|entry| entry["path"] == normalized_project_root(child.to_str().unwrap()))
            .unwrap();
        assert_eq!(revoked["derivedFrom"]["operation"], "git-worktree-open");
        assert_eq!(
            effective_workspace_trust(sibling.to_str().unwrap(), None),
            TrustLevel::Untrusted
        );
    }

    #[test]
    fn discovery_setting_off_keeps_a_linked_worktree_untrusted() {
        let _lock = crate::test_env_lock();
        let (env, _ledger) = TrustEnv::new();
        let dirs = TempDir::new().unwrap();
        let parent = dirs.path().join("checkout");
        let child = dirs.path().join("feature");
        std::fs::create_dir(&parent).unwrap();
        git(&parent, &["init"]);
        git(
            &parent,
            &[
                "-c",
                "user.name=Test",
                "-c",
                "user.email=test@example.invalid",
                "commit",
                "--allow-empty",
                "-m",
                "seed",
            ],
        );
        git(
            &parent,
            &["worktree", "add", "-b", "feature", child.to_str().unwrap()],
        );
        record_workspace_trust(parent.to_str().unwrap(), TrustDecision::Trust, ISO).unwrap();
        std::fs::write(
            env._home.path().join("config.json"),
            r#"{"permissions":{"inheritWorktreeTrust":false}}"#,
        )
        .unwrap();

        assert!(
            record_discovered_worktree_trust(child.to_str().unwrap(), ISO)
                .unwrap()
                .is_none()
        );
        assert_eq!(
            effective_workspace_trust(child.to_str().unwrap(), None),
            TrustLevel::Untrusted
        );
    }

    /// The whole point: a worktree Burin made from a trusted checkout becomes
    /// usable, and the grant says where it came from.
    #[test]
    fn a_worktree_derived_from_a_trusted_checkout_becomes_trusted_with_provenance() {
        let _lock = crate::test_env_lock();
        let (_env, ledger) = TrustEnv::new();
        let parent = TempDir::new().expect("parent");
        let child = TempDir::new().expect("child");
        let parent_root = parent.path().to_string_lossy().into_owned();
        let child_root = child.path().to_string_lossy().into_owned();

        record_workspace_trust(&parent_root, TrustDecision::Trust, ISO).expect("trust parent");
        assert_eq!(
            effective_workspace_trust(&child_root, None),
            TrustLevel::Untrusted,
            "control: the child must start untrusted, or this test proves nothing"
        );

        let result =
            record_derived_workspace_trust(&child_root, derived(&parent_root), ISO).expect("grant");
        assert_eq!(result["granted"], Value::Bool(true));
        assert_eq!(
            effective_workspace_trust(&child_root, None),
            TrustLevel::Trusted
        );

        let entry = entries(&ledger)
            .into_iter()
            .find(|entry| entry["path"] == Value::String(normalized_project_root(&child_root)))
            .expect("child entry");
        assert_eq!(
            entry["derivedFrom"]["path"],
            Value::String(normalized_project_root(&parent_root))
        );
        assert_eq!(
            entry["derivedFrom"]["operation"],
            Value::String("peer_coordination_isolation_worktree".to_string())
        );
    }

    /// Deriving from an untrusted root would manufacture trust that never
    /// existed anywhere. This is the property that keeps the feature from being
    /// blanket inheritance.
    #[test]
    fn a_worktree_of_an_untrusted_checkout_is_refused() {
        let _lock = crate::test_env_lock();
        let (_env, _ledger) = TrustEnv::new();
        let parent = TempDir::new().expect("parent");
        let child = TempDir::new().expect("child");
        let parent_root = parent.path().to_string_lossy().into_owned();
        let child_root = child.path().to_string_lossy().into_owned();

        let result =
            record_derived_workspace_trust(&child_root, derived(&parent_root), ISO).expect("call");
        assert_eq!(result["granted"], Value::Bool(false));
        assert_eq!(
            effective_workspace_trust(&child_root, None),
            TrustLevel::Untrusted
        );

        // Distrusted is not "trusted enough" either.
        record_workspace_trust(&parent_root, TrustDecision::Distrust, ISO).expect("distrust");
        let result =
            record_derived_workspace_trust(&child_root, derived(&parent_root), ISO).expect("call");
        assert_eq!(result["granted"], Value::Bool(false));
        assert_eq!(
            effective_workspace_trust(&child_root, None),
            TrustLevel::Untrusted
        );
    }

    /// Revocation has to stick. If Burin re-granted on the next pivot, the
    /// user's revocation would last exactly until the next run, which is not
    /// revocation.
    #[test]
    fn a_revoked_worktree_is_not_re_granted_on_the_next_pivot() {
        let _lock = crate::test_env_lock();
        let (_env, _ledger) = TrustEnv::new();
        let parent = TempDir::new().expect("parent");
        let child = TempDir::new().expect("child");
        let parent_root = parent.path().to_string_lossy().into_owned();
        let child_root = child.path().to_string_lossy().into_owned();

        record_workspace_trust(&parent_root, TrustDecision::Trust, ISO).expect("trust parent");
        record_derived_workspace_trust(&child_root, derived(&parent_root), ISO).expect("grant");
        assert_eq!(
            effective_workspace_trust(&child_root, None),
            TrustLevel::Trusted
        );

        record_workspace_trust(&child_root, TrustDecision::Distrust, ISO).expect("revoke");
        let again =
            record_derived_workspace_trust(&child_root, derived(&parent_root), ISO).expect("call");
        assert_eq!(again["granted"], Value::Bool(false));
        assert_eq!(
            effective_workspace_trust(&child_root, None),
            TrustLevel::Untrusted,
            "a re-grant would make revocation last only until the next pivot"
        );
    }

    /// The grant is an ordinary entry, so the inspection command already shows
    /// it and the forget path already removes it. No parallel store.
    #[test]
    fn a_derived_grant_is_listable_and_forgettable_like_any_other() {
        let _lock = crate::test_env_lock();
        let (_env, _ledger) = TrustEnv::new();
        let parent = TempDir::new().expect("parent");
        let child = TempDir::new().expect("child");
        let parent_root = parent.path().to_string_lossy().into_owned();
        let child_root = child.path().to_string_lossy().into_owned();

        record_workspace_trust(&parent_root, TrustDecision::Trust, ISO).expect("trust parent");
        record_derived_workspace_trust(&child_root, derived(&parent_root), ISO).expect("grant");

        let listed = list_workspace_trust();
        let shown = listed["entries"]
            .as_array()
            .expect("entries")
            .iter()
            .any(|entry| {
                entry["path"] == Value::String(normalized_project_root(&child_root))
                    && entry["derivedFrom"]["operation"].is_string()
            });
        assert!(shown, "the derived grant must be visible: {listed}");

        record_workspace_trust(&child_root, TrustDecision::Forget, ISO).expect("forget");
        assert_eq!(
            effective_workspace_trust(&child_root, None),
            TrustLevel::Untrusted
        );
    }
}

#[cfg(test)]
mod explicit_workspace_trust_tests {
    use super::workspace_trust_tests::TrustEnv;
    use super::*;

    #[test]
    fn path_shape_never_grants_workspace_trust() {
        let _lock = crate::test_env_lock();
        let (_env, _) = TrustEnv::new();
        for path in [
            "/tmp/project/.burin-evals/workspaces/go-12bd4b8cd688",
            "/tmp/project/.burin-live-evals/workspaces/rust-abc123456789",
            "/tmp/project/.burin-evals/trial-copies/py-test-1",
            "/tmp/project/.burin-evals",
            "/tmp/project/.burin-evals/old/20260716-162517",
            "/tmp/project/somewhere/workspaces/go-12bd4b8cd688",
            "/tmp/project/.burin-evals/workspaces/go-12bd4b8cd688/internal",
            "/tmp/project/burin-evals/workspaces/go-12bd4b8cd688",
        ] {
            assert_eq!(
                effective_workspace_trust(path, None),
                TrustLevel::Untrusted,
                "filesystem naming is not an authorization claim: {path}"
            );
        }
    }

    #[test]
    fn explicit_trust_is_the_typed_non_persistent_acknowledgement() {
        let _lock = crate::test_env_lock();
        let (_env, _) = TrustEnv::new();
        let workspace = "/tmp/project/.burin-evals/trial-copies/py-test-1";
        assert_eq!(
            effective_workspace_trust(workspace, Some(TrustLevel::Trusted)),
            TrustLevel::Trusted,
            "the invoking surface may explicitly acknowledge this run's workspace"
        );
        assert_eq!(
            effective_workspace_trust(workspace, None),
            TrustLevel::Untrusted,
            "without an explicit acknowledgement the same path stays untrusted"
        );
    }

    /// An untrusted workspace builds a deny document, and a trusted one builds
    /// nothing. If this ever inverts, the default-deny contract is broken.
    #[test]
    fn the_untrusted_document_is_what_denies_writes() {
        assert!(
            !untrusted_workspace_policy(TrustLevel::Untrusted)
                .rules
                .is_empty(),
            "an untrusted workspace must carry the deny rules"
        );
        assert!(
            untrusted_workspace_policy(TrustLevel::Trusted)
                .rules
                .is_empty(),
            "a trusted workspace must carry no deny rules"
        );
    }

    /// The production read. `build_effective_policy` is what the running agent
    /// actually consults, so this asserts both arms through the owning seam.
    #[test]
    fn explicit_trust_removes_only_the_untrusted_guard() {
        let _lock = crate::test_env_lock();
        let (_env, _) = TrustEnv::new();
        let denied_rule = "workspace-untrusted-read-only";

        let trusted = build_effective_policy(
            "/tmp/project/.burin-evals/trial-copies/py-test-1",
            ApprovalMode::Prompt,
            Some(TrustLevel::Trusted),
        );
        assert!(
            !trusted.rules.iter().any(|rule| rule.id == denied_rule),
            "the acknowledged workspace must not carry {denied_rule}"
        );
        assert!(
            trusted
                .rules
                .iter()
                .any(|rule| rule.id == "mode-prompt-all"),
            "explicit trust must not erase the independent approval-mode rule"
        );

        let unacknowledged = build_effective_policy(
            "/tmp/project/.burin-evals/trial-copies/py-test-1",
            ApprovalMode::Prompt,
            None,
        );
        assert!(
            unacknowledged
                .rules
                .iter()
                .any(|rule| rule.id == denied_rule),
            "the same unacknowledged checkout must still carry {denied_rule}; \
             without this the test passes for the wrong reason"
        );
    }
}
