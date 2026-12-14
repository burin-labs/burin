use serde::Deserialize;
use serde_json::Value;

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct EnvironmentProfileArtifacts {
    #[serde(default)]
    pub(crate) artifact_policies: Vec<ArtifactPolicy>,
    #[serde(default)]
    pub(crate) mcp_config_policy: Option<ArtifactPolicy>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct ArtifactPolicy {
    pub(crate) path: String,
    pub(crate) strategy: ArtifactPolicyStrategy,
    pub(crate) reason: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum ArtifactPolicyStrategy {
    Exclude,
    IsolatePerWorktree,
    LinkOrInstallFromLockfile,
    SyncFromMain,
}

impl ArtifactPolicyStrategy {
    pub(crate) fn is_disposable(&self) -> bool {
        matches!(
            self,
            Self::Exclude | Self::IsolatePerWorktree | Self::LinkOrInstallFromLockfile
        )
    }
}

pub(crate) fn parse_environment_profile(contents: &str) -> Option<EnvironmentProfileArtifacts> {
    serde_json::from_str(contents).ok()
}

pub(crate) fn normalize_environment_profile(value: &Value) -> Option<EnvironmentProfileArtifacts> {
    serde_json::from_value(value.clone()).ok()
}

#[cfg(test)]
mod tests {
    use super::{normalize_environment_profile, parse_environment_profile};
    use serde_json::json;

    #[test]
    fn malformed_policy_rejects_the_whole_profile_projection() {
        let missing_strategy = r#"{
            "artifactPolicies": [
                {"path": "node_modules", "strategy": "exclude"},
                {"path": "target"}
            ]
        }"#;
        assert!(parse_environment_profile(missing_strategy).is_none());

        let unknown_strategy = json!({
            "artifactPolicies": [
                {"path": "node_modules", "strategy": "deleteEverything"}
            ]
        });
        assert!(normalize_environment_profile(&unknown_strategy).is_none());
    }
}
