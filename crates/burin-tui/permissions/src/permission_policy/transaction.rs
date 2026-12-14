/// Typed failures shared by native and terminal policy mutations.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PolicyStoreError {
    ManagedPolicy { layer: Layer },
    WorkspaceAllowUnsupported,
    WorkspaceUntrusted,
    InvalidPolicy { path: String, problem: String },
    Storage { reason: String },
}

impl std::fmt::Display for PolicyStoreError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::ManagedPolicy { layer } => write!(
                formatter,
                "{} permission policy is managed and cannot be edited locally",
                layer.as_str()
            ),
            Self::WorkspaceAllowUnsupported => formatter.write_str(
                "workspace allow rules are not supported; save allow rules to the user policy",
            ),
            Self::WorkspaceUntrusted => formatter.write_str(
                "workspace permission policy is unavailable until workspace trust is enabled",
            ),
            Self::InvalidPolicy { path, problem } => write!(
                formatter,
                "permission policy at {path} is invalid: {problem}"
            ),
            Self::Storage { reason } => formatter.write_str(reason),
        }
    }
}

impl std::error::Error for PolicyStoreError {}

impl From<anyhow::Error> for PolicyStoreError {
    fn from(error: anyhow::Error) -> Self {
        error
            .downcast::<Self>()
            .unwrap_or_else(|error| Self::Storage {
                reason: error.to_string(),
            })
    }
}

/// Explicit host-selected document location, including native test overrides.
pub struct PolicyWriteTarget<'a> {
    pub project_root: &'a str,
    pub layer: Layer,
    pub path: &'a Path,
}

/// Decode a native rule through the persisted document's closed vocabulary.
pub fn parse_policy_rule(value: &Value) -> std::result::Result<Rule, String> {
    let document = parse_persisted_policy(&json!({"version": 1, "rules": [value]}))?;
    document
        .rules
        .into_iter()
        .next()
        .ok_or_else(|| "policy rule is absent".to_string())
}

fn record_policy_write_at<T>(
    target: PolicyWriteTarget<'_>,
    mutation: PolicyMutation,
    target_id: &str,
    write: impl FnOnce(&Path) -> Result<T>,
) -> Result<T> {
    if target.path.as_os_str().is_empty() {
        return Err(PolicyStoreError::InvalidPolicy {
            path: String::new(),
            problem: "policy path must not be empty".to_string(),
        }
        .into());
    }
    // Retain the lock through before/after receipt capture as well as the
    // mutation. A lock failure is still an audited failed attempt.
    let document_lock = (|| -> Result<_> {
        if let Some(parent) = target
            .path
            .parent()
            .filter(|path| !path.as_os_str().is_empty())
        {
            burin_tui_durable_file::create_private_dir_all(parent)?;
        }
        Ok(burin_tui_util::config_file::lock_document(target.path)?)
    })();
    mutation_receipt::record_mutation(
        Path::new(target.project_root),
        mutation_receipt::MutationIntent {
            subsystem: RECEIPT_SUBSYSTEM,
            action: mutation.as_str(),
            target_kind: mutation.target_kind(),
            target_id,
            scope: target.layer.as_str(),
        },
        mutation_receipt::ArtifactPlan::Known(&[target.path]),
        |_| {
            let _lock = document_lock
                .as_ref()
                .map_err(|error| anyhow!(error.to_string()))?;
            write(target.path)
        },
    )
}

#[cfg(test)]
mod policy_transaction_tests {
    use super::*;

    #[test]
    fn transaction_retains_the_document_lock_through_the_mutation() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("permission-policy.json");
        let project = root.path().to_str().unwrap();
        record_policy_write_at(
            PolicyWriteTarget {
                project_root: project,
                layer: Layer::User,
                path: &path,
            },
            PolicyMutation::LayerImport,
            "user",
            |locked_path| {
                let competing = std::fs::OpenOptions::new()
                    .read(true)
                    .write(true)
                    .open(burin_tui_util::config_file::lock_path(locked_path))?;
                assert!(matches!(
                    competing.try_lock(),
                    Err(std::fs::TryLockError::WouldBlock)
                ));
                let document = load_policy_document(locked_path).into_document()?;
                save_policy_document(locked_path, &document)
            },
        )
        .unwrap();
        assert!(matches!(
            load_policy_document(&path),
            PolicyLoadResult::Valid { .. }
        ));
        let competing = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(burin_tui_util::config_file::lock_path(&path))
            .unwrap();
        competing.try_lock().unwrap();
    }

    #[test]
    fn malformed_policy_is_rejected_without_replacing_its_bytes() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("permission-policy.json");
        let bytes = b"{ malformed existing policy";
        std::fs::write(&path, bytes).unwrap();
        let error = remove_policy_rule_at(
            PolicyWriteTarget {
                project_root: root.path().to_str().unwrap(),
                layer: Layer::User,
                path: &path,
            },
            "grant-a",
            None,
            PolicyMutation::ApprovalRevoke,
        )
        .unwrap_err();
        assert!(matches!(
            PolicyStoreError::from(error),
            PolicyStoreError::InvalidPolicy { .. }
        ));
        assert_eq!(std::fs::read(&path).unwrap(), bytes);
    }
}
