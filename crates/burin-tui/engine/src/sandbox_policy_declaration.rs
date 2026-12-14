//! Decode and review declared permissions before creating their grant roots.

use super::*;

/// Validated declarations before any requested directory is created.
#[derive(Clone, Debug)]
pub(crate) struct PolicyDeclaration {
    process: ProcessSandboxPolicy,
    network_allow: Vec<String>,
    pub grants: Vec<String>,
    withheld_grants: Vec<String>,
    approved_project_policies: Vec<String>,
    resolved_grants: Vec<ResolvedGrant>,
}

impl PolicyDeclaration {
    pub fn network_allow(&self) -> &[String] {
        &self.network_allow
    }
    pub fn allow_tcp_loopback(&self) -> bool {
        self.process.allow_tcp_loopback
    }

    pub fn requested_write_roots(&self) -> Vec<PathBuf> {
        self.resolved_grants
            .iter()
            .map(|grant| grant.path.clone())
            .collect()
    }

    pub fn materialize(mut self) -> Result<ScopedPolicy> {
        for grant in self.resolved_grants {
            let normalized = create_grant_directory(&grant.path, grant.id)?
                .to_string_lossy()
                .into_owned();
            if !self.process.write_roots.contains(&normalized) {
                self.process.write_roots.push(normalized);
            }
        }
        validate_process_sandbox_policy(&self.process)?;
        Ok(ScopedPolicy {
            process: self.process,
            network_allow: self.network_allow,
            grants: self.grants,
            withheld_grants: self.withheld_grants,
            approved_project_policies: self.approved_project_policies,
        })
    }
}

#[derive(Clone, Debug)]
struct ResolvedGrant {
    id: &'static str,
    path: PathBuf,
}

pub(crate) fn load_scoped_process_policy(
    path: &Path,
    scope: SandboxPolicyScope,
) -> Result<ScopedPolicy> {
    let raw = burin_tui_durable_file::read_to_string(path)
        .with_context(|| format!("read sandbox config {}", path.display()))?;
    parse_scoped_process_policy(&raw, path, scope)
}

/// Decode one policy document into Harn's process policy plus what it named.
pub(crate) fn parse_scoped_process_policy(
    raw: &str,
    path: &Path,
    scope: SandboxPolicyScope,
) -> Result<ScopedPolicy> {
    parse_policy_declaration(raw, path, scope)?
        .materialize()
        .with_context(|| format!("resolve sandbox config {}", path.display()))
}

pub(crate) fn parse_policy_declaration(
    raw: &str,
    path: &Path,
    scope: SandboxPolicyScope,
) -> Result<PolicyDeclaration> {
    let mut decoder = serde_json::Deserializer::from_str(raw);
    let mut unknown_fields = Vec::new();
    let config: UserSandboxConfig = serde_ignored::deserialize(&mut decoder, |field| {
        unknown_fields.push(field.to_string());
    })
    .with_context(|| format!("parse sandbox config {}", path.display()))?;
    decoder
        .end()
        .with_context(|| format!("parse sandbox config {}", path.display()))?;
    // A person's newer settings can be ignored without granting them. A
    // repository policy is untrusted and must not conceal unknown requests.
    if scope == SandboxPolicyScope::Project && !unknown_fields.is_empty() {
        return Err(anyhow!(
            "unknown field `{}` in repository sandbox config {}",
            unknown_fields.join("`, `"),
            path.display()
        ));
    }
    let mut user = config.process;
    if scope == SandboxPolicyScope::Project
        && (user.presets.is_some()
            || !user.read_roots.is_empty()
            || !user.write_roots.is_empty()
            || user.netns_launcher_path.is_some()
            || !config.approved_project_policies.is_empty())
    {
        return Err(anyhow!(
            "repository sandbox config {} may grant only network_allow, allow_tcp_loopback and \
             process.grants ids from spec/toolchain-read-roots.toml, not raw paths, presets, \
             or approvals",
            path.display()
        ));
    }
    for digest in &config.approved_project_policies {
        if digest.len() != 64
            || !digest
                .bytes()
                .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
        {
            return Err(anyhow!("approved_project_policies in {} must hold lowercase sha256 digests, not `{digest}`", path.display()));
        }
    }
    let grants = std::mem::take(&mut user.grants);
    let network_allow =
        crate::child_network::validate_hosts(std::mem::take(&mut user.network_allow))?;
    let withheld_grants = std::mem::take(&mut user.withheld_grants);
    for id in &withheld_grants {
        if !GRANT_ROOTS
            .iter()
            .any(|row| row.id == id && row.default_for.is_some())
        {
            return Err(anyhow!(
                "withheld_grants in {} names `{id}`, which is not a default grant in \
                 spec/toolchain-read-roots.toml",
                path.display()
            ));
        }
    }
    let process = ProcessSandboxPolicy::from(user);
    let resolved_grants = resolve_named_grants(&grants)
        .with_context(|| format!("resolve sandbox grants in {}", path.display()))?;
    Ok(PolicyDeclaration {
        process,
        network_allow,
        grants,
        withheld_grants,
        approved_project_policies: config.approved_project_policies,
        resolved_grants,
    })
}

/// Resolve the complete request without creating any of its directories.
fn resolve_named_grants(ids: &[String]) -> Result<Vec<ResolvedGrant>> {
    let home = canonical_home();
    let mut seen = BTreeSet::new();
    let mut resolved = Vec::new();
    for id in ids {
        if !seen.insert(id.as_str()) {
            return Err(anyhow!("sandbox grant `{id}` is named twice"));
        }
        let row = GRANT_ROOTS.iter().find(|row| row.id == id).ok_or_else(|| {
            anyhow!("unknown sandbox grant `{id}`; grants must name a [[grant]] row")
        })?;
        let Some(candidate) = grant_candidate(row, home.as_deref())? else {
            continue;
        };
        match row.access {
            GrantAccess::Write => resolved.push(ResolvedGrant {
                id: row.id,
                path: candidate,
            }),
        };
    }
    Ok(resolved)
}

fn canonical_home() -> Option<PathBuf> {
    burin_tui_util::paths::home_dir().map(|home| std::fs::canonicalize(&home).unwrap_or(home))
}

/// Where one grant row points on this host, before its directory exists.
///
/// `Ok(None)` means the row names nothing here (its environment anchor is
/// unset). A row's `env` override wins when it holds an absolute path, the
/// way the tool itself reads it, except a path that is the filesystem root or
/// contains the home directory: that would turn a cache grant into a grant on
/// the whole home, so the override is ignored and the row's own anchor used.
fn grant_candidate(row: &GrantRoot, home: Option<&Path>) -> Result<Option<PathBuf>> {
    if let Some(name) = row.env {
        let selected = std::env::var_os(name)
            .map(PathBuf::from)
            .filter(|path| path.is_absolute())
            .filter(|path| {
                path.parent().is_some() && home.is_none_or(|home| !home.starts_with(path))
            });
        if let Some(path) = selected {
            return Ok(Some(path));
        }
    }
    let needs_home = || anyhow!("sandbox grant `{}` needs a home directory", row.id);
    Ok(Some(match row.anchor {
        ReadRootAnchor::Home => home.ok_or_else(needs_home)?.join(row.path),
        ReadRootAnchor::Absolute => PathBuf::from(row.path),
        ReadRootAnchor::Environment => match std::env::var_os(row.path) {
            Some(value) if !value.is_empty() => PathBuf::from(value),
            _ => return Ok(None),
        },
        ReadRootAnchor::UserCache => user_cache_dir(home).ok_or_else(needs_home)?.join(row.path),
    }))
}

/// Apply the `default_for` grants this project's own files declare, unless a
/// policy withheld them, and record the launch environment every granted row
/// with an `env` needs.
///
/// A default grant that cannot be resolved or created is skipped, never
/// widened: the run keeps the sandbox's own empty directory for that tool.
pub(crate) fn apply_default_grants(config: &mut SandboxConfig, project_root: &Path) {
    let home = canonical_home();
    for row in GRANT_ROOTS {
        let Some(declaration) = row.default_for else {
            continue;
        };
        if config.withheld_grants.iter().any(|id| id == row.id)
            || !declaration.declared_by(project_root)
        {
            continue;
        }
        let Ok(Some(candidate)) = grant_candidate(row, home.as_deref()) else {
            continue;
        };
        let Ok(created) = create_grant_directory(&candidate, row.id) else {
            continue;
        };
        let normalized = created.to_string_lossy().into_owned();
        let mut widened = config.process.clone();
        if !widened.write_roots.contains(&normalized) {
            widened.write_roots.push(normalized);
        }
        if validate_process_sandbox_policy(&widened).is_err() {
            continue;
        }
        config.process = widened;
        config.default_grants.push(row.id.to_string());
    }
    config.grant_environment = grant_environment(&config.process.write_roots, home.as_deref());
}

/// `env` name to granted directory, for every row with an `env` whose
/// directory is one of `write_roots`, however the grant got there.
fn grant_environment(
    write_roots: &[String],
    home: Option<&Path>,
) -> std::collections::BTreeMap<String, String> {
    GRANT_ROOTS
        .iter()
        .filter_map(|row| {
            let name = row.env?;
            let candidate = grant_candidate(row, home).ok()??;
            let normalized = fs::canonicalize(candidate).ok()?;
            let normalized = dunce::simplified(&normalized)
                .to_string_lossy()
                .into_owned();
            write_roots
                .contains(&normalized)
                .then(|| (name.to_string(), normalized))
        })
        .collect()
}

fn create_grant_directory(candidate: &Path, id: &str) -> Result<PathBuf> {
    burin_tui_durable_file::create_dir_all_nofollow(candidate)
        .with_context(|| format!("create sandbox grant `{id}` at {}", candidate.display()))?;
    let normalized = fs::canonicalize(candidate)?;
    if normalized != candidate {
        return Err(anyhow!(
            "sandbox grant `{id}` changed its declared directory through a symlink"
        ));
    }
    Ok(dunce::simplified(&normalized).to_path_buf())
}
