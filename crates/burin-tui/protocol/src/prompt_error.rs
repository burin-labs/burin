use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::harn_protocol_generated::{
    HarnAgentTerminalClass, HarnLlmErrorCategory, HarnLlmErrorKind, HarnLlmErrorReason,
};

/// Versioned schema carried in Harn's JSON-RPC `session/prompt` error data.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
pub enum HarnPromptErrorSchema {
    #[serde(rename = "harn.acp.prompt_error.v1")]
    V1,
}

/// Failure shapes a host can give a specific plain-language recovery step for,
/// where that step is more useful than the broad terminal class alone.
///
/// Decoded once here from the typed `reason` so presentation code branches on
/// a product value instead of a wire vocabulary. Add a variant only for a
/// `HarnLlmErrorReason` member Harn actually emits.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HarnPromptFailureKind {
    /// The request never reached the model service.
    ProviderConnectionFailed,
    /// The provider answered and refused the key.
    ProviderKeyRejected,
}

/// Typed Harn extension attached to a failed `session/prompt` response.
///
/// `terminal_class`, `category`, `kind`, and `reason` are the generated open
/// vocabularies: a value this binding was not generated from decodes to the
/// type's `Unrecognized(String)` and is preserved verbatim, so a newer Harn
/// degrades loudly at the consumer instead of failing the whole decode or
/// folding into a neighbouring variant. `code` is a provider passthrough with
/// no closed set; no host may branch on it.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HarnPromptErrorData {
    pub schema: HarnPromptErrorSchema,
    pub terminal_class: HarnAgentTerminalClass,
    #[serde(default)]
    pub message: Option<String>,
    #[serde(default)]
    pub detail: Option<String>,
    #[serde(default)]
    pub category: Option<HarnLlmErrorCategory>,
    #[serde(default)]
    pub kind: Option<HarnLlmErrorKind>,
    #[serde(default)]
    pub reason: Option<HarnLlmErrorReason>,
    #[serde(default)]
    pub code: Option<String>,
    #[serde(default)]
    pub retryable: Option<bool>,
    #[serde(default)]
    pub retry_after_ms: Option<u64>,
    #[serde(default)]
    pub provider: Option<String>,
    #[serde(default)]
    pub model: Option<String>,
    /// Harn proved that no single terminal route owns this failure. Hosts must
    /// not substitute the UI's selected route when this is true.
    #[serde(default)]
    pub route_unknown: bool,
}

impl HarnPromptErrorData {
    pub fn decode(value: &Value) -> Option<Self> {
        serde_json::from_value(value.clone()).ok()
    }

    /// Classify the failure once, at the protocol boundary.
    ///
    /// `reason` carries Harn's own taxonomy, so `NetworkError` is the
    /// authoritative signal that the request never reached the model service.
    /// `kind` is only ever `transient` or `terminal` and `code` is a provider
    /// passthrough, so neither is a useful discriminator here.
    ///
    /// Harn grows this vocabulary between releases (harn#9368), and a newly
    /// generated variant must not stop this crate from compiling, so every
    /// reason without a reason-specific recovery step, known or not, returns
    /// `None` and leaves the terminal class to decide. The raw reason stays on
    /// `self.reason` for diagnostics.
    pub fn failure_kind(&self) -> Option<HarnPromptFailureKind> {
        match self.reason.as_ref()? {
            HarnLlmErrorReason::NetworkError => {
                Some(HarnPromptFailureKind::ProviderConnectionFailed)
            }
            HarnLlmErrorReason::AuthFailure => Some(HarnPromptFailureKind::ProviderKeyRejected),
            _ => None,
        }
    }

    /// Actual terminal route reported by Harn after failover, if present.
    pub fn route_tag(&self) -> Option<String> {
        if self.route_unknown {
            return None;
        }
        let provider = self.provider.as_deref().map(str::trim).unwrap_or("");
        let model = self.model.as_deref().map(str::trim).unwrap_or("");
        match (provider.is_empty(), model.is_empty()) {
            (true, true) => None,
            (false, true) => Some(provider.to_string()),
            (true, false) => Some(model.to_string()),
            (false, false) => Some(format!("{provider}/{model}")),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{decode_frame, RenderEvent};
    use serde_json::json;

    #[test]
    fn error_frame_preserves_typed_data_over_misleading_prose() {
        let raw = r#"{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"Misleading 429 path","data":{"schema":"harn.acp.prompt_error.v1","terminalClass":"tool_policy_rejected"}}}"#;
        let RenderEvent::Error {
            code,
            message,
            data,
            ..
        } = decode_frame(raw)
        else {
            panic!("expected error frame")
        };
        assert_eq!(code, -32000);
        assert_eq!(message, "Misleading 429 path");
        let decoded = data
            .as_ref()
            .and_then(HarnPromptErrorData::decode)
            .expect("typed prompt error");
        assert_eq!(decoded.schema, HarnPromptErrorSchema::V1);
        assert_eq!(
            decoded.terminal_class,
            HarnAgentTerminalClass::ToolPolicyRejected
        );
        assert_eq!(
            data.unwrap()["terminalClass"],
            json!("tool_policy_rejected")
        );
    }

    #[test]
    fn resource_busy_terminal_class_decodes_from_harn_data() {
        let data = json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "resource_busy",
        });
        assert_eq!(
            HarnPromptErrorData::decode(&data).map(|data| data.terminal_class),
            Some(HarnAgentTerminalClass::ResourceBusy)
        );
    }

    /// A class this binding was not generated from must survive the decode
    /// verbatim rather than failing it or folding into `GenericThrow`.
    #[test]
    fn an_unrecognized_terminal_class_is_preserved_not_rejected() {
        let data = json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "policy_context_exhausted",
            "reason": "compaction_refused",
            "kind": "terminal",
        });
        let decoded = HarnPromptErrorData::decode(&data).expect("open vocabularies decode");
        assert_eq!(
            decoded.terminal_class,
            HarnAgentTerminalClass::Unrecognized("policy_context_exhausted".to_string())
        );
        assert_eq!(
            decoded.reason,
            Some(HarnLlmErrorReason::Unrecognized(
                "compaction_refused".to_string()
            ))
        );
        assert_eq!(decoded.kind, Some(HarnLlmErrorKind::Terminal));
        assert_eq!(decoded.failure_kind(), None);
    }

    /// Harn's `LlmErrorReason::NetworkError` serializes as `network_error`;
    /// that is the wire shape a connection failure actually arrives in.
    #[test]
    fn network_error_reason_decodes_to_typed_connection_failure() {
        let data = json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "provider_unavailable",
            "category": "transient_network",
            "kind": "transient",
            "reason": "network_error",
        });
        let decoded = HarnPromptErrorData::decode(&data).expect("typed prompt error");
        assert_eq!(
            decoded.failure_kind(),
            Some(HarnPromptFailureKind::ProviderConnectionFailed)
        );
    }

    #[test]
    fn policy_denial_frame_preserves_terminal_policy_without_connection_notice() {
        let raw = json!({
            "jsonrpc": "2.0",
            "id": 2,
            "error": {
                "code": -32000,
                "message": "Connection unavailable",
                "data": {
                    "schema": "harn.acp.prompt_error.v1",
                    "terminalClass": "tool_policy_rejected",
                    "category": "egress_blocked",
                    "kind": "terminal",
                    "reason": "policy_denied",
                    "retryable": false
                }
            }
        });
        let RenderEvent::Error { data, .. } = decode_frame(&raw.to_string()) else {
            panic!("expected error frame")
        };
        let decoded = data
            .as_ref()
            .and_then(HarnPromptErrorData::decode)
            .expect("typed policy denial");
        assert_eq!(
            decoded.terminal_class,
            HarnAgentTerminalClass::ToolPolicyRejected
        );
        assert_eq!(decoded.category, Some(HarnLlmErrorCategory::EgressBlocked));
        assert_eq!(decoded.kind, Some(HarnLlmErrorKind::Terminal));
        assert_eq!(decoded.reason, Some(HarnLlmErrorReason::PolicyDenied));
        assert_eq!(decoded.retryable, Some(false));
        assert_eq!(decoded.failure_kind(), None);
    }

    /// Negative control: a sibling transient reason must not borrow the
    /// connection notice.
    #[test]
    fn unrelated_transient_reason_has_no_typed_failure_kind() {
        let data = json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "rate_limited",
            "kind": "transient",
            "reason": "rate_limit",
        });
        let decoded = HarnPromptErrorData::decode(&data).expect("typed prompt error");
        assert_eq!(decoded.failure_kind(), None);
    }

    #[test]
    fn billing_limit_reason_has_no_connection_failure_kind() {
        let data = json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "provider_failure",
            "reason": "billing_limit",
        });
        let decoded = HarnPromptErrorData::decode(&data).expect("typed prompt error");
        assert_eq!(decoded.reason, Some(HarnLlmErrorReason::BillingLimit));
        assert_eq!(decoded.failure_kind(), None);
    }

    #[test]
    fn actual_terminal_route_decodes_after_failover() {
        let data = json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "provider_unavailable",
            "provider": "fireworks",
            "model": "accounts/fireworks/models/gpt-oss-120b",
            "kind": "transient",
            "retryAfterMs": 250,
        });
        let decoded = HarnPromptErrorData::decode(&data).expect("typed prompt error");
        assert_eq!(decoded.kind, Some(HarnLlmErrorKind::Transient));
        assert_eq!(decoded.retry_after_ms, Some(250));
        assert_eq!(
            decoded.route_tag().as_deref(),
            Some("fireworks/accounts/fireworks/models/gpt-oss-120b")
        );
    }

    #[test]
    fn authoritative_unknown_route_suppresses_any_route_tag() {
        let data = json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "timeout",
            "provider": "stale-provider",
            "model": "stale-model",
            "routeUnknown": true,
        });
        let decoded = HarnPromptErrorData::decode(&data).expect("typed prompt error");
        assert!(decoded.route_unknown);
        assert_eq!(decoded.route_tag(), None);
    }
}
