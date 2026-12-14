//! User and managed policy for consequential external actions.

use std::path::Path;

use serde::Deserialize;

use crate::{
    ActionRequest, ApprovalMode, ManagedPolicy, Money, PolicyDecision, PolicyEvaluationOutcome,
    PolicyLayer, PolicyLayerEvaluation, PolicyOutcome, UserPolicy,
};

pub fn load_user_policy(config_path: &Path) -> Result<UserPolicy, String> {
    let raw = match std::fs::read_to_string(config_path) {
        Ok(raw) => raw,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Ok(UserPolicy::default())
        }
        Err(error) => return Err(error.to_string()),
    };
    let document: UserPolicyDocument =
        serde_json::from_str(&raw).map_err(|error| error.to_string())?;
    Ok(document.external_actions.unwrap_or_default())
}

/// Atomically update the typed user-policy subtree while preserving unrelated
/// and future configuration fields.
pub fn update_user_policy(
    config_path: &Path,
    mutate: impl FnOnce(&mut UserPolicy),
) -> Result<UserPolicy, String> {
    burin_tui_util::config_file::update_subtree(config_path, &["externalActions"], mutate)
        .map_err(|error| error.to_string())
}

pub fn load_managed_policy(path: &Path) -> Result<Option<ManagedPolicy>, String> {
    let raw = match std::fs::read_to_string(path) {
        Ok(raw) => raw,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.to_string()),
    };
    let document: ManagedPolicyDocument =
        serde_json::from_str(&raw).map_err(|error| error.to_string())?;
    Ok(Some(match document {
        ManagedPolicyDocument::Envelope(envelope) => envelope.external_actions,
        ManagedPolicyDocument::Policy(policy) => policy,
    }))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct UserPolicyDocument {
    #[serde(default)]
    external_actions: Option<UserPolicy>,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum ManagedPolicyDocument {
    Envelope(ManagedPolicyEnvelope),
    Policy(ManagedPolicy),
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ManagedPolicyEnvelope {
    external_actions: ManagedPolicy,
}

/// Apply the user choice and the (only stricter) managed envelope once.
pub fn evaluate(
    user: &UserPolicy,
    managed: Option<&ManagedPolicy>,
    request: &ActionRequest,
) -> PolicyDecision {
    let managed = managed.cloned().unwrap_or_default();
    let managed_id = managed.policy_id.clone();
    if managed.disable_external_actions {
        return decision(
            PolicyOutcome::Denied,
            "managed_disabled",
            "Your organization has disabled external actions.",
            managed_id,
            true,
        );
    }
    if !valid_action_request(request) {
        return decision(
            PolicyOutcome::Denied,
            "invalid_request",
            "The external action request is incomplete or too large.",
            managed_id,
            false,
        );
    }
    let environment = request.environment.trim().to_ascii_lowercase();
    if !matches!(environment.as_str(), "mock" | "test" | "live") {
        return decision(
            PolicyOutcome::Denied,
            "invalid_environment",
            "The action environment is invalid.",
            managed_id,
            false,
        );
    }
    let is_live = environment == "live";
    if is_live && (!user.live_actions_enabled || managed.forbid_live_actions) {
        return decision(
            PolicyOutcome::Denied,
            "live_disabled",
            "Live external actions are disabled.",
            managed_id,
            user.live_actions_enabled && managed.forbid_live_actions,
        );
    }
    let spend = match validated_spend(user, &managed, is_live, request.external_spend.as_ref()) {
        Ok(value) => value,
        Err(code) => {
            return decision(
                PolicyOutcome::Denied,
                code,
                "The external spend is outside the effective policy.",
                managed_id,
                code == "managed_spend_limit"
                    || (code == "currency_not_allowed"
                        && request.external_spend.as_ref().is_some_and(|money| {
                            money.currency.eq_ignore_ascii_case(&user.currency)
                        })),
            )
        }
    };
    let biometric_required =
        is_live && (user.require_biometric_for_live || managed.require_biometric_for_live);
    let biometric_present = request.authentication_assurance == "biometric"
        || request.authentication_assurance == "managed";
    if biometric_required && !biometric_present {
        return decision(
            PolicyOutcome::ApprovalRequired,
            "biometric_required",
            "Confirm this live action with biometric authentication.",
            managed_id,
            !user.require_biometric_for_live && managed.require_biometric_for_live,
        );
    }
    if user.approval_mode == ApprovalMode::Ask || managed.forbid_auto_approval {
        return decision(
            PolicyOutcome::ApprovalRequired,
            "approval_required",
            "Review and approve this exact action.",
            managed_id,
            user.approval_mode != ApprovalMode::Ask && managed.forbid_auto_approval,
        );
    }
    if !request.adversarial_review_passed {
        return decision(
            PolicyOutcome::ApprovalRequired,
            "adversarial_review_required",
            "Automatic approval requires a passing independent safety review.",
            managed_id,
            false,
        );
    }
    let auto_limit = if is_live {
        user.live_auto_limit_minor
    } else {
        user.test_auto_limit_minor
    };
    if spend
        .as_ref()
        .is_some_and(|money| money.amount_minor > auto_limit.max(0))
    {
        return decision(
            PolicyOutcome::ApprovalRequired,
            "auto_spend_limit",
            "The action exceeds your automatic-approval limit.",
            managed_id,
            false,
        );
    }
    PolicyDecision {
        schema: "burin.external_action_policy_decision.v1",
        outcome: PolicyOutcome::Authorized,
        reason_code: "adversarial_auto_authorized",
        message: "The exact action passed the effective automatic-approval policy.",
        authorization_method: if managed.policy_id.is_some() {
            "managed_policy"
        } else {
            "adversarial_auto"
        }
        .to_string(),
        authentication_assurance: if biometric_present {
            request.authentication_assurance.clone()
        } else {
            "session".to_string()
        },
        grant_ttl_ms: 5 * 60 * 1000,
        max_external_spend: spend,
        policy_evaluations: layer_evaluations(
            PolicyOutcome::Authorized,
            "adversarial_auto_authorized",
            managed_id.as_deref(),
            false,
        ),
        managed_policy_id: managed_id,
    }
}

fn valid_action_request(request: &ActionRequest) -> bool {
    [
        (&request.intent_fingerprint, 256),
        (&request.provider, 128),
        (&request.capability, 128),
        (&request.operation, 128),
        (&request.environment, 16),
        (&request.authentication_assurance, 64),
    ]
    .into_iter()
    .all(|(value, max)| {
        let trimmed = value.trim();
        !trimmed.is_empty() && trimmed.len() <= max && !trimmed.chars().any(char::is_control)
    })
}

fn validated_spend(
    user: &UserPolicy,
    managed: &ManagedPolicy,
    is_live: bool,
    spend: Option<&Money>,
) -> Result<Option<Money>, &'static str> {
    let Some(spend) = spend else { return Ok(None) };
    if spend.amount_minor < 0
        || spend.currency.len() != 3
        || !spend
            .currency
            .bytes()
            .all(|byte| byte.is_ascii_alphabetic())
    {
        return Err("invalid_spend");
    }
    let currency = spend.currency.to_ascii_uppercase();
    if currency != user.currency.to_ascii_uppercase()
        || managed
            .currency
            .as_ref()
            .is_some_and(|value| value.to_ascii_uppercase() != currency)
    {
        return Err("currency_not_allowed");
    }
    let managed_limit = if is_live {
        managed.max_live_spend_minor
    } else {
        managed.max_test_spend_minor
    };
    if managed_limit.is_some_and(|limit| spend.amount_minor > limit.max(0)) {
        return Err("managed_spend_limit");
    }
    Ok(Some(Money {
        currency,
        amount_minor: spend.amount_minor,
    }))
}

fn decision(
    outcome: PolicyOutcome,
    code: &'static str,
    message: &'static str,
    managed_policy_id: Option<String>,
    managed_caused: bool,
) -> PolicyDecision {
    PolicyDecision {
        schema: "burin.external_action_policy_decision.v1",
        outcome,
        reason_code: code,
        message,
        authorization_method: "manual".to_string(),
        authentication_assurance: "none".to_string(),
        grant_ttl_ms: 0,
        max_external_spend: None,
        policy_evaluations: layer_evaluations(
            outcome,
            code,
            managed_policy_id.as_deref(),
            managed_caused,
        ),
        managed_policy_id,
    }
}

fn layer_evaluations(
    outcome: PolicyOutcome,
    reason_code: &'static str,
    managed_policy_id: Option<&str>,
    managed_caused: bool,
) -> Vec<PolicyLayerEvaluation> {
    let effective = match outcome {
        PolicyOutcome::Authorized => PolicyEvaluationOutcome::Allowed,
        PolicyOutcome::ApprovalRequired => PolicyEvaluationOutcome::ApprovalRequired,
        PolicyOutcome::Denied => PolicyEvaluationOutcome::Denied,
    };
    let mut evaluations = vec![PolicyLayerEvaluation {
        layer: PolicyLayer::UserPolicy,
        outcome: if managed_caused {
            PolicyEvaluationOutcome::Allowed
        } else {
            effective
        },
        reason_code: if managed_caused {
            "allowed"
        } else {
            reason_code
        },
        policy_id: None,
    }];
    if managed_caused || managed_policy_id.is_some() {
        evaluations.push(PolicyLayerEvaluation {
            layer: PolicyLayer::ManagedPolicy,
            outcome: if managed_caused {
                effective
            } else {
                PolicyEvaluationOutcome::Allowed
            },
            reason_code: if managed_caused {
                reason_code
            } else {
                "allowed"
            },
            policy_id: managed_policy_id.map(str::to_string),
        });
    }
    evaluations
}
