//! Burin product envelopes over Harn's generated, value-free activity DTOs.

use burin_tui_protocol::{
    HarnExternalActionActivityRecord, HarnExternalActionActor,
    HarnExternalActionAuthorizationRecord, HarnExternalActionDecision,
    HarnExternalActionDisclosureReceipt, HarnExternalActionDispatchRecord, HarnExternalActionError,
    HarnExternalActionPolicyEvaluation, HarnExternalActionReceipt,
    HarnExternalActionReceiptReconciliation, HarnExternalActionReconciliationRecord,
    HarnExternalActionRequester, HarnExternalActionRetryLink, HarnToolPermissionActivityRecord,
};
use serde::{de::Error as _, Deserialize, Deserializer, Serialize};
use serde_json::{Map, Value};

pub type ActivityActor = HarnExternalActionActor;
pub type ActivityRequester = HarnExternalActionRequester;
pub type ActivityPolicyEvaluation = HarnExternalActionPolicyEvaluation;
pub type ActivityDecision = HarnExternalActionDecision;
pub type ActivityAuthorization = HarnExternalActionAuthorizationRecord;
pub type ActivityDisclosure = HarnExternalActionDisclosureReceipt;
pub type ActivityDispatch = HarnExternalActionDispatchRecord;
pub type ActivityReconciliation = HarnExternalActionReconciliationRecord;
pub type ReceiptError = HarnExternalActionError;
pub type ReceiptReconciliation = HarnExternalActionReceiptReconciliation;
pub type RetryLink = HarnExternalActionRetryLink;
pub type ReceiptRecord = HarnExternalActionReceipt;
pub type ActivityRecord = HarnExternalActionActivityRecord;
pub type PermissionActivityRecord = HarnToolPermissionActivityRecord;

/// One product activity row. Harn owns both contained wire contracts; Burin
/// owns only their local persistence and presentation as one history.
#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
#[serde(untagged)]
pub enum ActivityEntry {
    ExternalAction(Box<ActivityRecord>),
    ToolPermission(Box<PermissionActivityRecord>),
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct RecordRequest {
    pub activity: ActivityRecord,
}

impl<'de> Deserialize<'de> for RecordRequest {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let value = Value::deserialize(deserializer)?;
        let root = object(&value, "record request").map_err(D::Error::custom)?;
        reject_unknown(root, &["activity"], "record request").map_err(D::Error::custom)?;
        let activity = root
            .get("activity")
            .ok_or_else(|| D::Error::missing_field("activity"))?;
        validate_external_action_shape(activity).map_err(D::Error::custom)?;
        Ok(Self {
            activity: serde_json::from_value(activity.clone()).map_err(D::Error::custom)?,
        })
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RecordResult {
    pub recorded: bool,
    pub activity_id: String,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
pub struct LedgerView {
    pub schema: &'static str,
    pub entries: Vec<ActivityEntry>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SpendTotal {
    pub currency: String,
    pub amount_minor: i64,
    pub confirmed_actions: i64,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SpendSummary {
    pub schema: &'static str,
    pub since_ms: i64,
    pub totals: Vec<SpendTotal>,
}

fn validate_external_action_shape(value: &Value) -> Result<(), String> {
    let activity = object(value, "activity")?;
    reject_unknown(
        activity,
        &[
            "schema",
            "kind",
            "id",
            "action_id",
            "effect_fingerprint",
            "intent_fingerprint",
            "provider",
            "capability",
            "operation",
            "environment",
            "summary",
            "external_spend",
            "status",
            "updated_at_ms",
            "requester",
            "policy_evaluations",
            "decision",
            "authorization",
            "disclosure",
            "dispatch",
            "reconciliation",
            "receipt",
            "retry",
        ],
        "activity",
    )?;
    optional_object(activity, "external_spend", "external_spend", &money_shape)?;
    required_object(activity, "requester", "requester", &requester_shape)?;
    object_array(
        activity,
        "policy_evaluations",
        "policy_evaluations",
        &policy_evaluation_shape,
    )?;
    optional_object(activity, "decision", "decision", &decision_shape)?;
    optional_object(
        activity,
        "authorization",
        "authorization",
        &authorization_shape,
    )?;
    optional_object(activity, "disclosure", "disclosure", &disclosure_shape)?;
    required_object(activity, "dispatch", "dispatch", &dispatch_shape)?;
    optional_object(
        activity,
        "reconciliation",
        "reconciliation",
        &activity_reconciliation_shape,
    )?;
    optional_object(activity, "receipt", "receipt", &receipt_shape)?;
    optional_object(activity, "retry", "activity retry", &retry_shape)?;
    Ok(())
}

fn actor_shape(value: &Value) -> Result<(), String> {
    reject_unknown(object(value, "actor")?, &["kind", "id"], "actor")
}

fn money_shape(value: &Value) -> Result<(), String> {
    reject_unknown(
        object(value, "money")?,
        &["currency", "amount_minor"],
        "money",
    )
}

fn requester_shape(value: &Value) -> Result<(), String> {
    let requester = object(value, "requester")?;
    reject_unknown(
        requester,
        &[
            "actor",
            "agent_id",
            "model_provider",
            "model_id",
            "session_id",
            "run_id",
        ],
        "requester",
    )?;
    required_object(requester, "actor", "requester.actor", &actor_shape)
}

fn policy_evaluation_shape(value: &Value) -> Result<(), String> {
    reject_unknown(
        object(value, "policy evaluation")?,
        &["layer", "outcome", "reason_code", "policy_id"],
        "policy evaluation",
    )
}

fn decision_shape(value: &Value) -> Result<(), String> {
    let decision = object(value, "decision")?;
    reject_unknown(
        decision,
        &[
            "outcome",
            "decider",
            "decided_at_ms",
            "reason_code",
            "actor",
        ],
        "decision",
    )?;
    optional_object(decision, "actor", "decision.actor", &actor_shape)
}

fn authorization_shape(value: &Value) -> Result<(), String> {
    reject_unknown(
        object(value, "authorization")?,
        &[
            "method",
            "authentication_assurance",
            "issued_at_ms",
            "expires_at_ms",
        ],
        "authorization",
    )
}

fn disclosure_shape(value: &Value) -> Result<(), String> {
    reject_unknown(
        object(value, "disclosure")?,
        &[
            "recipient",
            "purpose",
            "field_classes",
            "source",
            "authentication_assurance",
        ],
        "disclosure",
    )
}

fn dispatch_shape(value: &Value) -> Result<(), String> {
    reject_unknown(
        object(value, "dispatch")?,
        &["attempted", "adapter_id"],
        "dispatch",
    )
}

fn activity_reconciliation_shape(value: &Value) -> Result<(), String> {
    reject_unknown(
        object(value, "reconciliation")?,
        &["attempted", "status", "attempt_id", "previous_receipt_id"],
        "reconciliation",
    )
}

fn receipt_shape(value: &Value) -> Result<(), String> {
    let receipt = object(value, "receipt")?;
    reject_unknown(
        receipt,
        &[
            "schema",
            "id",
            "action_id",
            "effect_fingerprint",
            "intent_fingerprint",
            "idempotency_key",
            "provider",
            "capability",
            "operation",
            "environment",
            "adapter_id",
            "outcome",
            "status",
            "next_action",
            "dispatch_attempted",
            "recorded_at_ms",
            "provider_action_id",
            "evidence_refs",
            "error",
            "reconciliation",
            "disclosure",
            "retry",
        ],
        "receipt",
    )?;
    optional_object(receipt, "error", "receipt.error", &receipt_error_shape)?;
    optional_object(
        receipt,
        "reconciliation",
        "receipt.reconciliation",
        &receipt_reconciliation_shape,
    )?;
    optional_object(
        receipt,
        "disclosure",
        "receipt.disclosure",
        &disclosure_shape,
    )?;
    optional_object(receipt, "retry", "receipt.retry", &retry_shape)
}

fn retry_shape(value: &Value) -> Result<(), String> {
    reject_unknown(
        object(value, "retry")?,
        &["schema", "previous_action_id", "previous_receipt_id"],
        "retry",
    )
}

fn receipt_error_shape(value: &Value) -> Result<(), String> {
    reject_unknown(
        object(value, "receipt error")?,
        &["kind", "code", "message", "retryable"],
        "receipt error",
    )
}

fn receipt_reconciliation_shape(value: &Value) -> Result<(), String> {
    reject_unknown(
        object(value, "receipt reconciliation")?,
        &["attempt_id", "previous_receipt_id"],
        "receipt reconciliation",
    )
}

fn object<'a>(value: &'a Value, name: &str) -> Result<&'a Map<String, Value>, String> {
    value
        .as_object()
        .ok_or_else(|| format!("{name} must be an object"))
}

fn reject_unknown(object: &Map<String, Value>, allowed: &[&str], name: &str) -> Result<(), String> {
    if let Some(key) = object.keys().find(|key| !allowed.contains(&key.as_str())) {
        return Err(format!("{name} contains unknown field `{key}`"));
    }
    Ok(())
}

fn required_object(
    parent: &Map<String, Value>,
    key: &str,
    name: &str,
    validate: &dyn Fn(&Value) -> Result<(), String>,
) -> Result<(), String> {
    validate(
        parent
            .get(key)
            .ok_or_else(|| format!("{name} is required"))?,
    )
}

fn optional_object(
    parent: &Map<String, Value>,
    key: &str,
    name: &str,
    validate: &dyn Fn(&Value) -> Result<(), String>,
) -> Result<(), String> {
    match parent.get(key) {
        Some(Value::Null) | None => Ok(()),
        Some(value) => validate(value).map_err(|error| format!("{name}: {error}")),
    }
}

fn object_array(
    parent: &Map<String, Value>,
    key: &str,
    name: &str,
    validate: &dyn Fn(&Value) -> Result<(), String>,
) -> Result<(), String> {
    let values = parent
        .get(key)
        .and_then(Value::as_array)
        .ok_or_else(|| format!("{name} must be an array"))?;
    for value in values {
        validate(value)?;
    }
    Ok(())
}
