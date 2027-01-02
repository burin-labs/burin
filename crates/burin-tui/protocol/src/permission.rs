//! Typed decoding for ACP permission requests and Harn permission activity.

use agent_client_protocol_schema::v1 as acp;
use agent_client_protocol_schema::v1::PermissionOptionKind;
use serde::Serialize;
use serde_json::Value;

use crate::HarnToolPermissionActivityRecord;

/// One validated ACP option projected into the UI's owned string model.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PermissionOptionFields {
    pub option_id: String,
    pub name: String,
    pub kind: PermissionOptionKind,
}

/// Derived presentation facts, separate from the unchanged policy receipt.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PermissionHoldReason {
    Policy(String),
    ReviewerDeclined {
        rationale: Option<String>,
    },
    /// This mode asks before every call to a connected server.
    Mode(String),
}

/// Request-side fields shared by the interactive modal and fallback responder.
/// [`decode_permission_request`] never uses this type as a failed-decode
/// sentinel.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PermissionRequestFields {
    /// ACP v1 defines the tool title as optional update metadata.
    pub tool_name: Option<String>,
    pub tool_call_id: String,
    pub request_id: String,
    pub raw_input: Option<Value>,
    /// Canonical ACP locations are the authority for path-scoped approval memory.
    pub locations: Vec<String>,
    /// Full model-visible description carried by Harn's ACP metadata.
    pub tool_description: Option<String>,
    pub tool_schema_changed: bool,
    /// Why this call is held for a person: a lethal-trifecta confirmation, or
    /// the reason the reviewer model declined it.
    pub risk_reason: Option<PermissionHoldReason>,
    /// The policy's own sentence when only the person may answer this, each
    /// time: no remembered, automatic or default yes counts.
    pub person_only: Option<String>,
    /// Malformed or unknown option kinds are excluded so callers fail closed.
    pub options: Vec<PermissionOptionFields>,
}

/// Why a canonical ACP permission request could not be decoded.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PermissionRequestDiagnosticKind {
    MalformedCanonicalRequest,
    MissingSessionId,
    MissingToolCallId,
}

/// Safe, value-free diagnostic for a malformed permission request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PermissionRequestDiagnostic {
    pub kind: PermissionRequestDiagnosticKind,
    locator: Option<String>,
}

impl PermissionRequestDiagnostic {
    /// A bounded display-safe request or tool-call locator, when the raw frame
    /// carried one. It is diagnostic only and is never used as wire identity.
    pub fn locator(&self) -> Option<&str> {
        self.locator.as_deref()
    }
}

/// A permission frame is either valid typed state or an explicit diagnostic.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DecodedPermissionRequest {
    Valid(Box<PermissionRequestFields>),
    Invalid(PermissionRequestDiagnostic),
}

impl DecodedPermissionRequest {
    pub fn fields(&self) -> Option<&PermissionRequestFields> {
        match self {
            Self::Valid(fields) => Some(fields.as_ref()),
            Self::Invalid(_) => None,
        }
    }

    /// Run a policy only for valid input. Invalid input and a policy with no
    /// answer both project to ACP cancellation at this owning seam.
    pub fn resolve_or_cancel(
        &self,
        decide: impl FnOnce(&PermissionRequestFields) -> Option<Value>,
    ) -> Value {
        match self {
            Self::Valid(fields) => {
                decide(fields.as_ref()).unwrap_or_else(permission_cancelled_outcome)
            }
            Self::Invalid(_) => permission_cancelled_outcome(),
        }
    }
}

impl PermissionRequestFields {
    /// Prefer one-shot permission; automatic policy must not create persistence.
    pub fn preferred_allow_option_id(&self) -> Option<&str> {
        self.options
            .iter()
            .find(|option| option.kind == PermissionOptionKind::AllowOnce)
            .map(|option| option.option_id.as_str())
    }

    /// The one-shot rejection, for a refusal that is a decision rather than an
    /// abort.
    ///
    /// `Cancelled` is the outcome for a request that went away — the turn was
    /// interrupted, the client vanished. A host that has *decided* not to permit
    /// the call should say so, because the agent's next move differs: a
    /// cancelled request invites a retry, a rejection does not. One-shot for the
    /// same reason as the allow side: an automatic answer must not write a
    /// standing decision the user never made.
    pub fn preferred_reject_option_id(&self) -> Option<&str> {
        self.options
            .iter()
            .find(|option| option.kind == PermissionOptionKind::RejectOnce)
            .map(|option| option.option_id.as_str())
    }
}

/// Decode canonical ACP permission params and project Harn metadata for the UI.
/// Invalid standard fields remain explicit and cannot reach a decision policy.
pub fn decode_permission_request(params: &Value) -> DecodedPermissionRequest {
    let locator = permission_request_locator(params);
    let Ok(request) = serde_json::from_value::<acp::RequestPermissionRequest>(params.clone())
    else {
        return DecodedPermissionRequest::Invalid(PermissionRequestDiagnostic {
            kind: PermissionRequestDiagnosticKind::MalformedCanonicalRequest,
            locator,
        });
    };
    if request.session_id.0.trim().is_empty() {
        return DecodedPermissionRequest::Invalid(PermissionRequestDiagnostic {
            kind: PermissionRequestDiagnosticKind::MissingSessionId,
            locator,
        });
    }
    let tool_call = request.tool_call;
    let raw_tool_call_id = tool_call.tool_call_id.0.to_string();
    // bc#8844: normalised ONCE, here, because this is the seam that owns the
    // wire shape. A permission can announce `tool-call_a1b2` for a row keyed
    // `call_a1b2`, and every consumer of this field addresses a timeline row,
    // whose owner CREATES a row when it does not find one. A raw id therefore
    // does not fail loudly downstream: it invents an empty second row and
    // leaves the real one untouched. Normalising per consumer means the next
    // consumer added reintroduces the defect, so the field itself carries the
    // row-addressable spelling. The raw id is kept only for `request_id`,
    // which goes back on the wire as harn's waitpoint key.
    let tool_call_id = crate::tool_call_dedup_key(&raw_tool_call_id).to_string();
    if tool_call_id.trim().is_empty() {
        return DecodedPermissionRequest::Invalid(PermissionRequestDiagnostic {
            kind: PermissionRequestDiagnosticKind::MissingToolCallId,
            locator,
        });
    }
    let tool_name = tool_call
        .fields
        .title
        .filter(|title| !title.trim().is_empty());
    let request_id = params
        .get("requestId")
        .and_then(Value::as_str)
        .filter(|id| !id.trim().is_empty())
        .unwrap_or(&raw_tool_call_id)
        .to_string();
    let raw_input = tool_call.fields.raw_input;
    let locations = tool_call
        .fields
        .locations
        .into_iter()
        .flatten()
        .map(|location| location.path.to_string_lossy().into_owned())
        .collect();

    let harn_meta = tool_call.meta.as_ref().and_then(|meta| meta.get("harn"));
    let descriptor = harn_meta.and_then(|harn| harn.get("toolDescriptor"));
    let tool_description = descriptor
        .and_then(|value| value.get("description"))
        .and_then(Value::as_str)
        .map(str::to_string);
    let tool_schema_changed = descriptor
        .and_then(|value| value.get("schemaChanged"))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let policy_decision = harn_meta.and_then(|harn| harn.get("policyDecision"));
    let person_only = policy_decision.and_then(person_only_reason);
    let has_trifecta = policy_decision
        .and_then(|policy| policy.get("risk_labels"))
        .and_then(Value::as_array)
        .is_some_and(|labels| {
            labels
                .iter()
                .any(|label| label.as_str() == Some("lethal_trifecta"))
        });
    let risk_reason = if has_trifecta {
        policy_decision
            .and_then(|policy| policy.get("reason"))
            .and_then(Value::as_str)
            .map(|reason| PermissionHoldReason::Policy(reason.to_string()))
    } else if let Some(reason) = &person_only {
        Some(match approval_metadata(policy_decision, "mode") {
            Some(mode) => PermissionHoldReason::Mode(mode.to_string()),
            None => PermissionHoldReason::Policy(reason.clone()),
        })
    } else {
        policy_decision.and_then(reviewer_decline_reason)
    };
    let options = request
        .options
        .into_iter()
        .filter(|option| !option.option_id.0.is_empty() && !option.name.is_empty())
        .map(|option| PermissionOptionFields {
            option_id: option.option_id.to_string(),
            name: option.name,
            kind: option.kind,
        })
        .collect();

    DecodedPermissionRequest::Valid(Box::new(PermissionRequestFields {
        tool_name,
        tool_call_id,
        request_id,
        raw_input,
        locations,
        tool_description,
        tool_schema_changed,
        risk_reason,
        person_only,
        options,
    }))
}

fn approval_metadata<'a>(policy_decision: Option<&'a Value>, key: &str) -> Option<&'a str> {
    policy_decision?
        .pointer("/required_approval/metadata")?
        .get(key)?
        .as_str()
}

/// The one place that decides whether a question is the person's alone.
///
/// Every authority a rule names counts, also one this app does not know, so a
/// newer pipeline never gets a yes the person did not give. The folder question
/// by itself is the exception: once the folder is trusted, the ordinary rules
/// answer the call.
fn person_only_reason(policy_decision: &Value) -> Option<String> {
    let authority = policy_decision.pointer("/required_approval/metadata/authority")?;
    let folder_only = authority.as_str() == Some("workspace_trust")
        && approval_metadata(Some(policy_decision), "mode").is_none();
    (!authority.is_null() && !folder_only).then(|| {
        policy_decision
            .get("reason")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string()
    })
}

/// Why the reviewer model sent this call on to a person, when it did.
///
/// Harn records a reviewer that answered and declined on the decision receipt
/// (`auto_review`), then puts the same call to the host. Without this line the
/// person would see a bare prompt under `auto-review` and could not tell a
/// routine ask from one the reviewer found out of scope. A decline the reviewer
/// could not answer (timeout, no reviewer) is not its verdict and says nothing.
fn reviewer_decline_reason(policy_decision: &Value) -> Option<PermissionHoldReason> {
    let review = policy_decision.get("auto_review")?;
    let answered = review.get("reviewer_answered")?.as_bool()?;
    let approved = review.get("approved")?.as_bool()?;
    if !answered || approved {
        return None;
    }
    let rationale = review
        .get("rationale")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .map(str::to_string);
    Some(PermissionHoldReason::ReviewerDeclined { rationale })
}

fn permission_request_locator(params: &Value) -> Option<String> {
    [
        ("request", params.get("requestId")),
        ("tool call", params.pointer("/toolCall/toolCallId")),
    ]
    .into_iter()
    .find_map(|(label, value)| {
        let id = value?.as_str()?.trim();
        let safe = id
            .chars()
            .take(80)
            .map(|character| {
                if character.is_ascii_alphanumeric() || "-_.:/".contains(character) {
                    character
                } else {
                    '?'
                }
            })
            .collect::<String>();
        (!safe.is_empty()).then(|| format!("{label} {safe}"))
    })
}

pub fn permission_selected_outcome(option_id: &str) -> Value {
    acp_value(&acp::RequestPermissionResponse::new(
        acp::RequestPermissionOutcome::Selected(acp::SelectedPermissionOutcome::new(
            option_id.to_string(),
        )),
    ))
}

/// Refuse and tell the agent why. Harn reads `reason` beside the outcome.
pub fn permission_refused_outcome(option_id: &str, reason: &str) -> Value {
    let mut response = permission_selected_outcome(option_id);
    response["reason"] = Value::String(reason.to_string());
    response
}

pub fn permission_cancelled_outcome() -> Value {
    acp_value(&acp::RequestPermissionResponse::new(
        acp::RequestPermissionOutcome::Cancelled,
    ))
}

pub(super) fn decode_permission_activity(
    value: &Value,
) -> Option<HarnToolPermissionActivityRecord> {
    let root = value.as_object()?;
    has_only_keys(
        root,
        &[
            "schema",
            "kind",
            "id",
            "request_id",
            "tool_name",
            "scope",
            "outcome",
            "decider",
            "policy_evaluations",
            "grant",
            "requester",
            "occurred_at_ms",
        ],
    )
    .then_some(())?;
    has_only_keys(
        root.get("scope")?.as_object()?,
        &["tool_kind", "side_effect", "capabilities"],
    )
    .then_some(())?;
    for evidence in root.get("policy_evaluations")?.as_array()? {
        has_only_keys(
            evidence.as_object()?,
            &["layer", "outcome", "rule_id", "risk_labels"],
        )
        .then_some(())?;
    }
    if let Some(grant) = root.get("grant").filter(|grant| !grant.is_null()) {
        has_only_keys(grant.as_object()?, &["scope", "expires", "reusable"]).then_some(())?;
    }
    has_only_keys(
        root.get("requester")?.as_object()?,
        &["session_id", "agent_id", "model_provider", "model_id"],
    )
    .then_some(())?;
    serde_json::from_value(value.clone()).ok()
}

fn has_only_keys(object: &serde_json::Map<String, Value>, allowed: &[&str]) -> bool {
    object.keys().all(|key| allowed.contains(&key.as_str()))
}

fn acp_value(value: &impl Serialize) -> Value {
    serde_json::to_value(value).expect("official ACP schema values must serialize")
}
