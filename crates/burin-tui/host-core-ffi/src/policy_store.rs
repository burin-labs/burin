//! Native mutations delegate to the terminal's policy document transaction.

use std::path::Path;

use burin_tui_permissions::permission_policy::{
    self, PolicyMutation, PolicyWriteTarget, TrustLevel,
};
pub use burin_tui_permissions::permission_policy::{Layer as StoredPolicyLayer, PolicyStoreError};

#[uniffi::remote(Enum)]
enum StoredPolicyLayer {
    User,
    Workspace,
}

#[uniffi::remote(Error)]
enum PolicyStoreError {
    ManagedPolicy { layer: StoredPolicyLayer },
    WorkspaceAllowUnsupported,
    WorkspaceUntrusted,
    InvalidPolicy { path: String, problem: String },
    Storage { reason: String },
}

#[uniffi::export]
pub fn remember_permission_policy_rule(
    project_root: String,
    policy_path: String,
    layer: StoredPolicyLayer,
    rule_json: String,
    workspace_trusted: bool,
    now_iso: String,
) -> Result<String, PolicyStoreError> {
    let value =
        serde_json::from_str(&rule_json).map_err(|error| PolicyStoreError::InvalidPolicy {
            path: policy_path.clone(),
            problem: error.to_string(),
        })?;
    let rule = permission_policy::parse_policy_rule(&value).map_err(|problem| {
        PolicyStoreError::InvalidPolicy {
            path: policy_path.clone(),
            problem,
        }
    })?;
    let id = rule.id.clone();
    let document = permission_policy::add_policy_rule_at(
        PolicyWriteTarget {
            project_root: &project_root,
            layer,
            path: Path::new(&policy_path),
        },
        rule,
        &now_iso,
        Some(if workspace_trusted {
            TrustLevel::Trusted
        } else {
            TrustLevel::Untrusted
        }),
        PolicyMutation::ApprovalRemember,
    )
    .map_err(PolicyStoreError::from)?;
    document
        .rules
        .into_iter()
        .find(|rule| rule.id == id)
        .map(|rule| rule.to_json().to_string())
        .ok_or_else(|| PolicyStoreError::Storage {
            reason: "saved permission rule is absent from its transaction result".to_string(),
        })
}

#[uniffi::export]
pub fn remove_permission_policy_rule(
    project_root: String,
    policy_path: String,
    layer: StoredPolicyLayer,
    rule_id: String,
    workspace_trusted: bool,
) -> Result<bool, PolicyStoreError> {
    permission_policy::remove_policy_rule_at(
        PolicyWriteTarget {
            project_root: &project_root,
            layer,
            path: Path::new(&policy_path),
        },
        &rule_id,
        Some(if workspace_trusted {
            TrustLevel::Trusted
        } else {
            TrustLevel::Untrusted
        }),
        PolicyMutation::RuleRemove,
    )
    .map(|(_, removed)| removed)
    .map_err(PolicyStoreError::from)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn rule(reason: &str) -> String {
        json!({"id":"native-approval", "action":"allow", "match":{"tool":"read"},
            "source":"burin-approval-memory", "reason":reason})
        .to_string()
    }

    #[test]
    fn native_mutations_share_rule_metadata_and_report_actual_removal() {
        let root = tempfile::tempdir().unwrap();
        let project = root.path().to_string_lossy().into_owned();
        let path = root
            .path()
            .join("policy.json")
            .to_string_lossy()
            .into_owned();
        let first = remember_permission_policy_rule(
            project.clone(),
            path.clone(),
            StoredPolicyLayer::User,
            rule("first"),
            true,
            "2026-11-01T00:00:00Z".into(),
        )
        .unwrap();
        let second = remember_permission_policy_rule(
            project.clone(),
            path.clone(),
            StoredPolicyLayer::User,
            rule("updated"),
            true,
            "2026-11-02T00:00:00Z".into(),
        )
        .unwrap();
        let first: serde_json::Value = serde_json::from_str(&first).unwrap();
        let second: serde_json::Value = serde_json::from_str(&second).unwrap();
        assert_eq!(first["created_at"], second["created_at"]);
        assert_eq!(second["reason"], "updated");
        assert!(remove_permission_policy_rule(
            project.clone(),
            path.clone(),
            StoredPolicyLayer::User,
            "native-approval".into(),
            true
        )
        .unwrap());
        assert!(!remove_permission_policy_rule(
            project,
            path,
            StoredPolicyLayer::User,
            "native-approval".into(),
            true
        )
        .unwrap());
    }

    #[test]
    fn native_writer_preserves_managed_documents_and_rejects_unknown_rule_fields() {
        let root = tempfile::tempdir().unwrap();
        let project = root.path().to_string_lossy().into_owned();
        let path = root.path().join("policy.json");
        let before = br#"{"version":1,"managed":true,"rules":[]}"#;
        std::fs::write(&path, before).unwrap();
        let name = path.to_string_lossy().into_owned();
        let denied = remember_permission_policy_rule(
            project.clone(),
            name.clone(),
            StoredPolicyLayer::User,
            rule("ignored"),
            true,
            "now".into(),
        )
        .unwrap_err();
        assert!(matches!(
            denied,
            PolicyStoreError::ManagedPolicy {
                layer: StoredPolicyLayer::User
            }
        ));
        assert_eq!(std::fs::read(&path).unwrap(), before);
        let invalid = json!({"id":"x", "action":"allow", "match":{"tool":"read"}, "unknown":true});
        let denied = remember_permission_policy_rule(
            project,
            name,
            StoredPolicyLayer::User,
            invalid.to_string(),
            true,
            "now".into(),
        )
        .unwrap_err();
        assert!(matches!(denied, PolicyStoreError::InvalidPolicy { .. }));
        assert_eq!(std::fs::read(&path).unwrap(), before);
    }
}
