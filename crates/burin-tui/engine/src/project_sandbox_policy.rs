//! A repository's own sandbox grants, `.burin/sandbox.json`, opened only for
//! the exact bytes the person approved.
//!
//! The file lives in the checkout, so the agent or a pull request can rewrite
//! it. Loading it as found would let a change grant itself authority on the
//! next run. The person's approval pins a SHA-256 of the file in their own
//! sandbox policy (`approved_project_policies`); an edited file has another
//! digest and grants nothing until it is approved again. The grant surface a
//! digest can open is still the closed project subset: registry grant ids
//! and loopback, never raw roots or presets.

use std::path::{Path, PathBuf};

use anyhow::{anyhow, Context, Result};
use serde_json::{json, Value};

use crate::sandbox::{
    apply_default_grants, default_sandbox_config_path, load_user_sandbox_config_from_process,
    parse_policy_declaration, parse_scoped_process_policy, sandbox_config_env_path,
    sandbox_config_path_from, validate_process_sandbox_policy, SandboxConfig, SandboxPolicyScope,
    ScopedPolicy, BURIN_PROJECT_SANDBOX_CONFIG_ENV,
};

/// Where a repository declares the grants its own checks need.
pub const PROJECT_SANDBOX_POLICY_PATH: &str = ".burin/sandbox.json";

/// The command that approves the current file, quoted by every notice.
pub const APPROVE_PROJECT_SANDBOX_COMMAND: &str = "burin headless sandbox approve-project";

/// Field of the person's sandbox policy that holds approved digests.
const APPROVED_FIELD: &str = "approved_project_policies";

/// Who put the repository's grants into this run, if anyone.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ProjectPolicySource {
    /// The workspace declares nothing.
    #[default]
    Absent,
    /// A trusted launcher named the file in `BURIN_PROJECT_SANDBOX_CONFIG`.
    Launcher,
    /// The workspace file, whose digest the person approved.
    Approved,
    /// The workspace file exists but its digest is not approved: not loaded.
    Unapproved,
}

impl ProjectPolicySource {
    fn as_str(self) -> &'static str {
        match self {
            Self::Absent => "absent",
            Self::Launcher => "launcher",
            Self::Approved => "approved",
            Self::Unapproved => "unapproved",
        }
    }
}

/// The repository policy this run considered, for the receipt and the notice.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ProjectPolicyState {
    pub source: ProjectPolicySource,
    pub path: Option<String>,
    pub sha256: Option<String>,
}

impl ProjectPolicyState {
    pub fn review(&self, project_root: &Path) -> Result<ProjectPolicyReview> {
        if self.source != ProjectPolicySource::Unapproved {
            return Err(anyhow!("this project does not need a permissions review"));
        }
        let review = review_project_sandbox_policy(project_root)?;
        if self.sha256.as_deref() != Some(review.sha256.as_str()) {
            return Err(ProjectPolicyChanged.into());
        }
        Ok(review)
    }

    pub fn report(&self) -> Value {
        json!({
            "source": self.source.as_str(),
            "path": self.path,
            "sha256": self.sha256,
        })
    }

    /// A surface-neutral notice; each host owns its own review controls.
    pub fn notice(&self) -> Option<String> {
        (self.source == ProjectPolicySource::Unapproved).then(|| {
            "This project requests extra permissions. They are not enabled. Review project permissions to change them.".to_string()
        })
    }
}

/// An immutable, validated request. Only the reviewed digest can be approved.
#[derive(Clone, Debug)]
pub struct ProjectPolicyReview {
    project_root: PathBuf,
    path: PathBuf,
    sha256: String,
    declaration: crate::sandbox::PolicyDeclaration,
}

impl ProjectPolicyReview {
    pub fn sha256(&self) -> &str {
        &self.sha256
    }
    pub fn requested_write_roots(&self) -> Vec<PathBuf> {
        self.declaration.requested_write_roots()
    }
    pub fn allow_tcp_loopback(&self) -> bool {
        self.declaration.allow_tcp_loopback()
    }
    pub fn network_allow(&self) -> &[String] {
        self.declaration.network_allow()
    }
    pub fn has_permissions(&self) -> bool {
        self.allow_tcp_loopback()
            || !self.declaration.grants.is_empty()
            || !self.network_allow().is_empty()
    }
    pub fn is_for_project(&self, root: &Path) -> bool {
        root.canonicalize()
            .is_ok_and(|root| root == self.project_root)
    }
}

#[derive(Debug)]
pub struct ProjectPolicyChanged;

impl std::fmt::Display for ProjectPolicyChanged {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .write_str("The project permissions file changed. Review it again before allowing it.")
    }
}
impl std::error::Error for ProjectPolicyChanged {}

/// Read and validate a request without materializing any requested grant.
pub fn review_project_sandbox_policy(project_root: &Path) -> Result<ProjectPolicyReview> {
    let project_root = project_root
        .canonicalize()
        .context("resolve project folder")?;
    let path = workspace_policy_path(&project_root).ok_or_else(|| {
        anyhow!(
            "{} declares no sandbox grants ({} is missing)",
            project_root.display(),
            PROJECT_SANDBOX_POLICY_PATH
        )
    })?;
    let raw = burin_tui_durable_file::read_to_string(&path)
        .with_context(|| format!("read {}", path.display()))?;
    let declaration = parse_policy_declaration(&raw, &path, SandboxPolicyScope::Project)?;
    Ok(ProjectPolicyReview {
        project_root,
        path,
        sha256: digest(raw.as_bytes()),
        declaration,
    })
}

pub(crate) fn digest(bytes: &[u8]) -> String {
    burin_tui_permissions::sha256_hex(bytes)
}

/// The workspace's declared policy, when the file exists.
pub(crate) fn workspace_policy_path(project_root: &Path) -> Option<PathBuf> {
    let path = project_root.join(PROJECT_SANDBOX_POLICY_PATH);
    path.is_file().then_some(path)
}

/// The person's policy merged with the repository's declared grants.
///
/// A launcher's `BURIN_PROJECT_SANDBOX_CONFIG` wins. Otherwise the workspace's
/// `.burin/sandbox.json` is merged only when the person approved its digest;
/// an unapproved file is recorded, not loaded.
///
/// Then the project's `default_for` grants apply, after every policy had its
/// chance to withhold them.
pub(crate) fn load_sandbox_config_from_process(
    project_root: Option<&Path>,
) -> Result<SandboxConfig> {
    let mut config = load_declared_sandbox_config(project_root)?;
    if let Some(project_root) = project_root {
        apply_default_grants(&mut config, project_root);
    }
    Ok(config)
}

fn load_declared_sandbox_config(project_root: Option<&Path>) -> Result<SandboxConfig> {
    let (mut config, approved) = load_user_sandbox_config_from_process()?;
    let (path, source) = if let Some(path) =
        sandbox_config_path_from(std::env::var_os(BURIN_PROJECT_SANDBOX_CONFIG_ENV).as_deref())
    {
        if !path.exists() {
            return Err(anyhow!(
                "{} points to {}, but that file does not exist",
                BURIN_PROJECT_SANDBOX_CONFIG_ENV,
                path.display()
            ));
        }
        (path, ProjectPolicySource::Launcher)
    } else if let Some(path) = project_root.and_then(workspace_policy_path) {
        (path, ProjectPolicySource::Approved)
    } else {
        return Ok(config);
    };
    // Hash and parse the same bytes, so the approved file is the loaded one.
    let raw = burin_tui_durable_file::read_to_string(&path)
        .with_context(|| format!("read sandbox config {}", path.display()))?;
    let sha256 = digest(raw.as_bytes());
    let approved_here = source == ProjectPolicySource::Launcher || approved.contains(&sha256);
    config.project_policy = ProjectPolicyState {
        source: if approved_here {
            source
        } else {
            ProjectPolicySource::Unapproved
        },
        path: Some(path.to_string_lossy().into_owned()),
        sha256: Some(sha256),
    };
    if !approved_here {
        return Ok(config);
    }
    let ScopedPolicy {
        process: project,
        network_allow,
        grants,
        withheld_grants,
        ..
    } = parse_scoped_process_policy(&raw, &path, SandboxPolicyScope::Project)?;
    for id in withheld_grants {
        if !config.withheld_grants.contains(&id) {
            config.withheld_grants.push(id);
        }
    }
    for root in project.read_roots {
        if !config.process.read_roots.contains(&root) {
            config.process.read_roots.push(root);
        }
    }
    for root in project.write_roots {
        if !config.process.write_roots.contains(&root) {
            config.process.write_roots.push(root);
        }
    }
    config.process.allow_tcp_loopback |= project.allow_tcp_loopback;
    for host in network_allow {
        if !config.network_allow.contains(&host) {
            config.network_allow.push(host);
        }
    }
    crate::child_network::validate_host_count(config.network_allow.len())?;
    validate_process_sandbox_policy(&config.process)?;
    config.project_grants = grants;
    Ok(config)
}

/// The person's policy file: the one the loader reads.
fn user_policy_path() -> Result<PathBuf> {
    sandbox_config_env_path()
        .or_else(default_sandbox_config_path)
        .ok_or_else(|| anyhow!("no Burin config directory to record the approval in"))
}

/// `sandbox approve-project`: approve the workspace's current policy bytes.
///
/// Validated under the project scope first, so a file the loader would refuse
/// is never approved.
pub fn approve_project_sandbox_policy(project_root: &Path) -> Result<Value> {
    approve_project_sandbox_review(&review_project_sandbox_policy(project_root)?)
}

pub fn approve_project_sandbox_review(review: &ProjectPolicyReview) -> Result<Value> {
    let current = burin_tui_durable_file::read(&review.path)
        .with_context(|| format!("read {}", review.path.display()))?;
    if digest(&current) != review.sha256 {
        return Err(ProjectPolicyChanged.into());
    }
    let declared = review.declaration.clone().materialize()?;
    let sha256 = &review.sha256;
    let user_path = user_policy_path()?;
    edit_approvals(&user_path, |approved| {
        if !approved.contains(sha256) {
            approved.push(sha256.to_string());
        }
    })?;
    Ok(json!({
        "path": review.path.to_string_lossy(),
        "sha256": sha256,
        "grants": declared.grants,
        "network_allow": declared.network_allow,
        "allow_tcp_loopback": declared.process.allow_tcp_loopback,
        "user_policy_path": user_path.to_string_lossy(),
        "summary": [format!(
            "Approved {} (sha256 {sha256}). Agent runs in any workspace with these exact bytes \
             get its grants; an edited file needs a new approval.",
            review.path.display()
        )],
    }))
}

/// `sandbox revoke-project [<sha256>]`: withdraw an approval, by default the
/// one for the workspace's current file.
pub fn revoke_project_sandbox_policy(project_root: &Path, sha256: Option<&str>) -> Result<Value> {
    let sha256 = match sha256 {
        Some(value) => value.to_ascii_lowercase(),
        None => {
            let path = workspace_policy_path(project_root).ok_or_else(|| {
                anyhow!("{PROJECT_SANDBOX_POLICY_PATH} is missing; name the sha256 to revoke")
            })?;
            digest(&burin_tui_durable_file::read(&path)?)
        }
    };
    let user_path = user_policy_path()?;
    let mut removed = false;
    edit_approvals(&user_path, |approved| {
        let before = approved.len();
        approved.retain(|entry| entry != &sha256);
        removed = approved.len() != before;
    })?;
    if !removed {
        return Err(anyhow!("sha256 {sha256} is not an approved project policy"));
    }
    Ok(json!({
        "sha256": sha256,
        "user_policy_path": user_path.to_string_lossy(),
        "summary": [format!("Revoked the project sandbox policy approval {sha256}.")],
    }))
}

/// Change only the approval list, keeping every other field of the person's
/// policy, and refuse to write a document the loader would then reject.
fn edit_approvals(user_path: &Path, edit: impl FnOnce(&mut Vec<String>)) -> Result<()> {
    let _lock = burin_tui_util::config_file::lock_document(user_path)?;
    let mut document: Value = if user_path.exists() {
        let raw = burin_tui_durable_file::read_to_string(user_path)
            .with_context(|| format!("read {}", user_path.display()))?;
        serde_json::from_str(&raw).with_context(|| format!("parse {}", user_path.display()))?
    } else {
        json!({})
    };
    let object = document
        .as_object_mut()
        .ok_or_else(|| anyhow!("{} is not a JSON object", user_path.display()))?;
    let mut approved: Vec<String> = match object.get(APPROVED_FIELD) {
        Some(value) => serde_json::from_value(value.clone())
            .with_context(|| format!("{APPROVED_FIELD} in {}", user_path.display()))?,
        None => Vec::new(),
    };
    edit(&mut approved);
    if approved.is_empty() {
        object.remove(APPROVED_FIELD);
    } else {
        object.insert(APPROVED_FIELD.to_string(), json!(approved));
    }
    let rendered = serde_json::to_string_pretty(&document)?;
    parse_scoped_process_policy(&rendered, user_path, SandboxPolicyScope::User)
        .with_context(|| format!("the edited {} would not load", user_path.display()))?;
    if let Some(parent) = user_path.parent() {
        burin_tui_durable_file::create_private_dir_all(parent)?;
    }
    burin_tui_durable_file::replace(user_path, format!("{rendered}\n").as_bytes())
        .with_context(|| format!("write {}", user_path.display()))?;
    Ok(())
}

#[cfg(test)]
#[path = "project_sandbox_policy_tests.rs"]
mod tests;
