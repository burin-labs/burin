//! Typed configuration and wire projections for external-action policy.

use serde::{Deserialize, Serialize};

use crate::Money;

#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ApprovalMode {
    #[default]
    Ask,
    AdversarialAuto,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
#[serde(deny_unknown_fields)]
pub struct UserPolicy {
    #[serde(default)]
    pub approval_mode: ApprovalMode,
    #[serde(default)]
    pub live_actions_enabled: bool,
    #[serde(default = "default_true")]
    pub require_biometric_for_live: bool,
    #[serde(default = "default_test_auto_limit_minor")]
    pub test_auto_limit_minor: i64,
    #[serde(default)]
    pub live_auto_limit_minor: i64,
    #[serde(default = "default_currency")]
    pub currency: String,
    #[serde(default)]
    pub safety_reviewer: SafetyReviewerConfig,
}

impl Default for UserPolicy {
    fn default() -> Self {
        Self {
            approval_mode: ApprovalMode::Ask,
            live_actions_enabled: false,
            require_biometric_for_live: true,
            test_auto_limit_minor: default_test_auto_limit_minor(),
            live_auto_limit_minor: 0,
            currency: default_currency(),
            safety_reviewer: SafetyReviewerConfig::default(),
        }
    }
}

/// Optional independent model route for automatic safety review.
///
/// Empty fields ask Harn's model catalog for a different-family reviewer. The
/// action still fails closed when no independent route can be proved.
#[derive(Clone, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
#[serde(deny_unknown_fields)]
pub struct SafetyReviewerConfig {
    #[serde(default)]
    pub provider: String,
    #[serde(default)]
    pub model: String,
}

fn default_test_auto_limit_minor() -> i64 {
    10_000_000
}

fn default_true() -> bool {
    true
}

fn default_currency() -> String {
    "USD".to_string()
}

#[derive(Clone, Debug, Default, Deserialize, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
#[serde(deny_unknown_fields)]
pub struct ManagedPolicy {
    #[serde(default)]
    pub disable_external_actions: bool,
    #[serde(default)]
    pub forbid_auto_approval: bool,
    #[serde(default)]
    pub forbid_live_actions: bool,
    #[serde(default)]
    pub require_biometric_for_live: bool,
    #[serde(default)]
    pub require_reauthentication_for_profile: bool,
    #[serde(default)]
    pub forbid_automatic_profile_disclosure: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_test_spend_minor: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_live_spend_minor: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub currency: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub policy_id: Option<String>,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
#[serde(deny_unknown_fields)]
pub struct ActionRequest {
    pub intent_fingerprint: String,
    pub provider: String,
    pub capability: String,
    pub operation: String,
    pub environment: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub external_spend: Option<Money>,
    #[serde(default)]
    pub adversarial_review_passed: bool,
    #[serde(default)]
    pub authentication_assurance: String,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum PolicyOutcome {
    Authorized,
    ApprovalRequired,
    Denied,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum PolicyLayer {
    UserPolicy,
    ManagedPolicy,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum PolicyEvaluationOutcome {
    Allowed,
    Denied,
    ApprovalRequired,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PolicyLayerEvaluation {
    pub layer: PolicyLayer,
    pub outcome: PolicyEvaluationOutcome,
    pub reason_code: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub policy_id: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PolicyDecision {
    pub schema: &'static str,
    pub outcome: PolicyOutcome,
    pub reason_code: &'static str,
    pub message: &'static str,
    pub authorization_method: String,
    pub authentication_assurance: String,
    pub grant_ttl_ms: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub max_external_spend: Option<Money>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub managed_policy_id: Option<String>,
    pub policy_evaluations: Vec<PolicyLayerEvaluation>,
}
