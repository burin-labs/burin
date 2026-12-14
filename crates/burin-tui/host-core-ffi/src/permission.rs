//! Native transport for Harn's explicit-input permission contract.
//!
//! This boundary never loads a policy, obtains credentials, or executes tools.

#[cfg(test)]
mod tests;

use harn_vm::orchestration::{PolicyAction, ToolApprovalPolicy, ToolApprovalRequest};
use serde_json::Value;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PermissionError {
    InvalidPolicy { reason: String },
    InvalidRequest { reason: String },
    InvalidDecision { reason: String },
}

impl std::fmt::Display for PermissionError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::InvalidPolicy { reason } => write!(f, "Invalid permission policy: {reason}"),
            Self::InvalidRequest { reason } => write!(f, "Invalid permission request: {reason}"),
            Self::InvalidDecision { reason } => write!(f, "Invalid permission decision: {reason}"),
        }
    }
}
impl std::error::Error for PermissionError {}

/// Accept the documented Harn policy and raw request JSON without lossy host
/// decoding. The complete structured PolicyEvaluation is returned unchanged.
pub fn evaluate_approval_policy(
    policy_json: String,
    request_json: String,
) -> Result<String, PermissionError> {
    let policy: Value =
        serde_json::from_str(&policy_json).map_err(|error| PermissionError::InvalidPolicy {
            reason: error.to_string(),
        })?;
    let policy = ToolApprovalPolicy::from_host_json(policy)
        .map_err(|reason| PermissionError::InvalidPolicy { reason })?;
    let request: Value =
        serde_json::from_str(&request_json).map_err(|error| PermissionError::InvalidRequest {
            reason: error.to_string(),
        })?;
    let request = ToolApprovalRequest::from_host_json(request)
        .map_err(|reason| PermissionError::InvalidRequest { reason })?;
    serde_json::to_string(&policy.evaluate_request(&request)).map_err(|error| {
        PermissionError::InvalidDecision {
            reason: error.to_string(),
        }
    })
}

/// Harn captures all arguments and workspace authority in an opaque matcher.
/// Native persistence never derives authority from receipt display text.
pub fn capture_approval_decision(
    request_json: String,
    allow: bool,
) -> Result<String, PermissionError> {
    let request: Value =
        serde_json::from_str(&request_json).map_err(|error| PermissionError::InvalidRequest {
            reason: error.to_string(),
        })?;
    let request = ToolApprovalRequest::from_host_json(request)
        .map_err(|reason| PermissionError::InvalidRequest { reason })?;
    let rule = request
        .capture_decision(if allow {
            PolicyAction::Allow
        } else {
            PolicyAction::Deny
        })
        .map_err(|reason| PermissionError::InvalidDecision { reason })?;
    let mut matcher =
        serde_json::to_value(&rule.matches).map_err(|error| PermissionError::InvalidDecision {
            reason: error.to_string(),
        })?;
    // Harn's internal optional repeat guard serializes as null. Absent fields
    // carry no constraint and do not belong in the persisted matcher vocabulary.
    if let Some(fields) = matcher.as_object_mut() {
        fields.retain(|_, value| !value.is_null());
    }
    Ok(matcher.to_string())
}
