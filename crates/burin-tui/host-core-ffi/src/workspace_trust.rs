use std::path::Path;

pub use burin_tui_permissions::permission_policy::TrustDecision;
use burin_tui_permissions::permission_policy::{self, DerivedTrust};

#[uniffi::remote(Enum)]
enum TrustDecision {
    Trust,
    Distrust,
    Forget,
}

#[derive(Debug, uniffi::Error)]
pub enum WorkspaceTrustError {
    Storage { reason: String },
}

impl std::fmt::Display for WorkspaceTrustError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Storage { reason } => f.write_str(reason),
        }
    }
}

impl std::error::Error for WorkspaceTrustError {}

#[uniffi::export]
pub fn read_only_until_trusted() -> String {
    burin_tui_permissions::READ_ONLY_UNTIL_TRUSTED.to_string()
}

#[derive(uniffi::Record)]
pub struct WorkspaceTrustIdentity {
    pub id: String,
    pub path: String,
}

#[uniffi::export]
pub fn workspace_trust_identity(project_root: String) -> WorkspaceTrustIdentity {
    let identity = permission_policy::workspace_trust_identity(&project_root);
    WorkspaceTrustIdentity {
        id: identity.id,
        path: identity.path,
    }
}

#[uniffi::export]
pub fn folders_that_are_no_project(
    temporary: String,
    home: String,
    burin_home: String,
) -> Vec<String> {
    burin_tui_util::paths::folders_that_are_no_project(
        Path::new(&temporary),
        Path::new(&home),
        Path::new(&burin_home),
    )
    .iter()
    .map(|folder| folder.to_string_lossy().into_owned())
    .collect()
}

#[uniffi::export]
pub fn workspace_trust_record(ledger_path: String, project_root: String) -> Option<String> {
    permission_policy::workspace_trust_record_at(Path::new(&ledger_path), &project_root)
        .map(|entry| entry.to_string())
}

#[uniffi::export]
pub fn inherited_workspace_policy_parent(
    ledger_path: String,
    project_root: String,
) -> Option<String> {
    permission_policy::inherited_policy_parent_at(&project_root, Path::new(&ledger_path))
}

#[uniffi::export]
pub fn record_workspace_trust(
    ledger_path: String,
    project_root: String,
    decision: TrustDecision,
    now_iso: String,
) -> Result<String, WorkspaceTrustError> {
    permission_policy::record_workspace_trust_at(
        Path::new(&ledger_path),
        &project_root,
        decision,
        &now_iso,
    )
    .map(|outcome| outcome.to_string())
    .map_err(|error| WorkspaceTrustError::Storage {
        reason: error.to_string(),
    })
}

#[uniffi::export]
pub fn record_derived_workspace_trust(
    ledger_path: String,
    project_root: String,
    parent_root: String,
    operation: String,
    now_iso: String,
) -> Result<String, WorkspaceTrustError> {
    permission_policy::record_derived_workspace_trust_at(
        Path::new(&ledger_path),
        &project_root,
        DerivedTrust {
            parent_root: &parent_root,
            operation: &operation,
        },
        &now_iso,
    )
    .map(|outcome| outcome.to_string())
    .map_err(|error| WorkspaceTrustError::Storage {
        reason: error.to_string(),
    })
}

#[uniffi::export]
pub fn workspace_trust_records(ledger_path: String) -> String {
    permission_policy::list_workspace_trust_at(Path::new(&ledger_path)).to_string()
}
