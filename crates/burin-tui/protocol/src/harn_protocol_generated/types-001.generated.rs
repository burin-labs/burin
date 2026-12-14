use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::{Map, Value};

pub const HARN_TOOL_PERMISSION_DECISION_SCHEMA: &str = "harn.tool_permission_decision.v1";
pub const HARN_TOOL_PERMISSION_ACTIVITY_SCHEMA: &str = "harn.tool_permission_activity.v1";

pub const HARN_EXTERNAL_ACTION_ACTIVITY_SCHEMA: &str = "harn.external_action_activity.v1";
pub const HARN_EXTERNAL_ACTION_RECEIPT_SCHEMA: &str = "harn.external_action_receipt.v1";

/// Upstream ACP schema version Harn tracks.
pub const ACP_SCHEMA_COMPATIBILITY: &str =
    "agentclientprotocol/agent-client-protocol schema v1.26.0";

/// JSON-RPC method for `_harn/agentEvent` extension notifications.
pub const HARN_AGENT_EVENT_METHOD: &str = "_harn/agentEvent";

/// JSON-RPC method for Harn's provider catalog extension.
pub const HARN_PROVIDER_CATALOG_METHOD: &str = "_harn/providerCatalog";

/// Schema discriminator for typed `session/prompt` JSON-RPC error data.
pub const ACP_PROMPT_ERROR_DATA_SCHEMA: &str = "harn.acp.prompt_error.v1";

/// Closed external-action outcomes owned by `std/external_action/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnExternalActionOutcome {
    #[serde(rename = "confirmed")]
    Confirmed,
    #[serde(rename = "denied")]
    Denied,
    #[serde(rename = "failed_before_dispatch")]
    FailedBeforeDispatch,
    #[serde(rename = "rejected")]
    Rejected,
    #[serde(rename = "indeterminate")]
    Indeterminate,
}

impl HarnExternalActionOutcome {
    pub const ALL: &'static [Self] = &[
        Self::Confirmed,
        Self::Denied,
        Self::FailedBeforeDispatch,
        Self::Rejected,
        Self::Indeterminate,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Confirmed => "confirmed",
            Self::Denied => "denied",
            Self::FailedBeforeDispatch => "failed_before_dispatch",
            Self::Rejected => "rejected",
            Self::Indeterminate => "indeterminate",
        }
    }
}

/// Closed external-action receipt statuses owned by `std/external_action/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnExternalActionReceiptStatus {
    #[serde(rename = "confirmed")]
    Confirmed,
    #[serde(rename = "denied")]
    Denied,
    #[serde(rename = "failed_before_dispatch")]
    FailedBeforeDispatch,
    #[serde(rename = "rejected")]
    Rejected,
    #[serde(rename = "reconciliation_required")]
    ReconciliationRequired,
}

impl HarnExternalActionReceiptStatus {
    pub const ALL: &'static [Self] = &[
        Self::Confirmed,
        Self::Denied,
        Self::FailedBeforeDispatch,
        Self::Rejected,
        Self::ReconciliationRequired,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Confirmed => "confirmed",
            Self::Denied => "denied",
            Self::FailedBeforeDispatch => "failed_before_dispatch",
            Self::Rejected => "rejected",
            Self::ReconciliationRequired => "reconciliation_required",
        }
    }
}

/// Closed external-action next actions owned by `std/external_action/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnExternalActionNextAction {
    #[serde(rename = "none")]
    None,
    #[serde(rename = "reconcile")]
    Reconcile,
}

impl HarnExternalActionNextAction {
    pub const ALL: &'static [Self] = &[Self::None, Self::Reconcile];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::Reconcile => "reconcile",
        }
    }
}

/// Closed external-action environments owned by `std/external_action/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnExternalActionEnvironment {
    #[serde(rename = "mock")]
    Mock,
    #[serde(rename = "test")]
    Test,
    #[serde(rename = "live")]
    Live,
}

impl HarnExternalActionEnvironment {
    pub const ALL: &'static [Self] = &[Self::Mock, Self::Test, Self::Live];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Mock => "mock",
            Self::Test => "test",
            Self::Live => "live",
        }
    }
}

/// Closed external-action authorization methods owned by `std/external_action/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnExternalActionAuthorizationMethod {
    #[serde(rename = "manual")]
    Manual,
    #[serde(rename = "policy")]
    Policy,
    #[serde(rename = "adversarial_auto")]
    AdversarialAuto,
    #[serde(rename = "managed_policy")]
    ManagedPolicy,
    #[serde(rename = "test_fixture")]
    TestFixture,
}

impl HarnExternalActionAuthorizationMethod {
    pub const ALL: &'static [Self] = &[
        Self::Manual,
        Self::Policy,
        Self::AdversarialAuto,
        Self::ManagedPolicy,
        Self::TestFixture,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Manual => "manual",
            Self::Policy => "policy",
            Self::AdversarialAuto => "adversarial_auto",
            Self::ManagedPolicy => "managed_policy",
            Self::TestFixture => "test_fixture",
        }
    }
}

/// Closed external-action authentication assurances owned by `std/external_action/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnExternalActionAuthenticationAssurance {
    #[serde(rename = "none")]
    None,
    #[serde(rename = "session")]
    Session,
    #[serde(rename = "biometric")]
    Biometric,
    #[serde(rename = "managed")]
    Managed,
}

impl HarnExternalActionAuthenticationAssurance {
    pub const ALL: &'static [Self] = &[Self::None, Self::Session, Self::Biometric, Self::Managed];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::Session => "session",
            Self::Biometric => "biometric",
            Self::Managed => "managed",
        }
    }
}

/// Closed external-action disclosure sources owned by `std/external_action/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnExternalActionDisclosureSource {
    #[serde(rename = "user_profile")]
    UserProfile,
    #[serde(rename = "fictional_test_fixture")]
    FictionalTestFixture,
}

impl HarnExternalActionDisclosureSource {
    pub const ALL: &'static [Self] = &[Self::UserProfile, Self::FictionalTestFixture];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::UserProfile => "user_profile",
            Self::FictionalTestFixture => "fictional_test_fixture",
        }
    }
}

/// Closed external-action error kinds owned by `std/external_action/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnExternalActionErrorKind {
    #[serde(rename = "invalid_intent")]
    InvalidIntent,
    #[serde(rename = "invalid_grant")]
    InvalidGrant,
    #[serde(rename = "invalid_policy")]
    InvalidPolicy,
    #[serde(rename = "adapter_unavailable")]
    AdapterUnavailable,
    #[serde(rename = "adapter_failure")]
    AdapterFailure,
    #[serde(rename = "malformed_adapter_result")]
    MalformedAdapterResult,
    #[serde(rename = "disclosure_unavailable")]
    DisclosureUnavailable,
    #[serde(rename = "disclosure_refused")]
    DisclosureRefused,
    #[serde(rename = "malformed_disclosure")]
    MalformedDisclosure,
    #[serde(rename = "invalid_reconciliation")]
    InvalidReconciliation,
}

impl HarnExternalActionErrorKind {
    pub const ALL: &'static [Self] = &[
        Self::InvalidIntent,
        Self::InvalidGrant,
        Self::InvalidPolicy,
        Self::AdapterUnavailable,
        Self::AdapterFailure,
        Self::MalformedAdapterResult,
        Self::DisclosureUnavailable,
        Self::DisclosureRefused,
        Self::MalformedDisclosure,
        Self::InvalidReconciliation,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::InvalidIntent => "invalid_intent",
            Self::InvalidGrant => "invalid_grant",
            Self::InvalidPolicy => "invalid_policy",
            Self::AdapterUnavailable => "adapter_unavailable",
            Self::AdapterFailure => "adapter_failure",
            Self::MalformedAdapterResult => "malformed_adapter_result",
            Self::DisclosureUnavailable => "disclosure_unavailable",
            Self::DisclosureRefused => "disclosure_refused",
            Self::MalformedDisclosure => "malformed_disclosure",
            Self::InvalidReconciliation => "invalid_reconciliation",
        }
    }
}

/// Closed external-action protected field classes owned by `std/external_action/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnExternalActionProtectedFieldClass {
    #[serde(rename = "legal_identity")]
    LegalIdentity,
    #[serde(rename = "birth_date")]
    BirthDate,
    #[serde(rename = "contact_details")]
    ContactDetails,
    #[serde(rename = "accessibility_needs")]
    AccessibilityNeeds,
    #[serde(rename = "loyalty_accounts")]
    LoyaltyAccounts,
    #[serde(rename = "travel_documents")]
    TravelDocuments,
}

impl HarnExternalActionProtectedFieldClass {
    pub const ALL: &'static [Self] = &[
        Self::LegalIdentity,
        Self::BirthDate,
        Self::ContactDetails,
        Self::AccessibilityNeeds,
        Self::LoyaltyAccounts,
        Self::TravelDocuments,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::LegalIdentity => "legal_identity",
            Self::BirthDate => "birth_date",
            Self::ContactDetails => "contact_details",
            Self::AccessibilityNeeds => "accessibility_needs",
            Self::LoyaltyAccounts => "loyalty_accounts",
            Self::TravelDocuments => "travel_documents",
        }
    }
}

/// Closed external-action passenger genders owned by `std/external_action/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnExternalActionPassengerGender {
    #[serde(rename = "m")]
    M,
    #[serde(rename = "f")]
    F,
}

impl HarnExternalActionPassengerGender {
    pub const ALL: &'static [Self] = &[Self::M, Self::F];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::M => "m",
            Self::F => "f",
        }
    }
}

/// Closed external-action activity statuses owned by `std/external_action/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnExternalActionActivityStatus {
    #[serde(rename = "proposed")]
    Proposed,
    #[serde(rename = "approval_pending")]
    ApprovalPending,
    #[serde(rename = "denied")]
    Denied,
    #[serde(rename = "cancelled")]
    Cancelled,
    #[serde(rename = "timed_out")]
    TimedOut,
    #[serde(rename = "dispatch_pending")]
    DispatchPending,
    #[serde(rename = "confirmed")]
    Confirmed,
    #[serde(rename = "failed_before_dispatch")]
    FailedBeforeDispatch,
    #[serde(rename = "rejected")]
    Rejected,
    #[serde(rename = "reconciliation_required")]
    ReconciliationRequired,
}

impl HarnExternalActionActivityStatus {
    pub const ALL: &'static [Self] = &[
        Self::Proposed,
        Self::ApprovalPending,
        Self::Denied,
        Self::Cancelled,
        Self::TimedOut,
        Self::DispatchPending,
        Self::Confirmed,
        Self::FailedBeforeDispatch,
        Self::Rejected,
        Self::ReconciliationRequired,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Proposed => "proposed",
            Self::ApprovalPending => "approval_pending",
            Self::Denied => "denied",
            Self::Cancelled => "cancelled",
            Self::TimedOut => "timed_out",
            Self::DispatchPending => "dispatch_pending",
            Self::Confirmed => "confirmed",
            Self::FailedBeforeDispatch => "failed_before_dispatch",
            Self::Rejected => "rejected",
            Self::ReconciliationRequired => "reconciliation_required",
        }
    }
}

/// Closed external-action policy layers owned by `std/external_action/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnExternalActionPolicyLayer {
    #[serde(rename = "user_policy")]
    UserPolicy,
    #[serde(rename = "managed_policy")]
    ManagedPolicy,
    #[serde(rename = "adversarial_reviewer")]
    AdversarialReviewer,
    #[serde(rename = "remembered_rule")]
    RememberedRule,
}

impl HarnExternalActionPolicyLayer {
    pub const ALL: &'static [Self] = &[
        Self::UserPolicy,
        Self::ManagedPolicy,
        Self::AdversarialReviewer,
        Self::RememberedRule,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::UserPolicy => "user_policy",
            Self::ManagedPolicy => "managed_policy",
            Self::AdversarialReviewer => "adversarial_reviewer",
            Self::RememberedRule => "remembered_rule",
        }
    }
}

/// Closed external-action policy evaluation outcomes owned by `std/external_action/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnExternalActionPolicyEvaluationOutcome {
    #[serde(rename = "allowed")]
    Allowed,
    #[serde(rename = "denied")]
    Denied,
    #[serde(rename = "approval_required")]
    ApprovalRequired,
    #[serde(rename = "unavailable")]
    Unavailable,
}

impl HarnExternalActionPolicyEvaluationOutcome {
    pub const ALL: &'static [Self] = &[
        Self::Allowed,
        Self::Denied,
        Self::ApprovalRequired,
        Self::Unavailable,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Allowed => "allowed",
            Self::Denied => "denied",
            Self::ApprovalRequired => "approval_required",
            Self::Unavailable => "unavailable",
        }
    }
}

/// Closed external-action decision outcomes owned by `std/external_action/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnExternalActionDecisionOutcome {
    #[serde(rename = "approved")]
    Approved,
    #[serde(rename = "denied")]
    Denied,
    #[serde(rename = "timed_out")]
    TimedOut,
    #[serde(rename = "cancelled")]
    Cancelled,
}

impl HarnExternalActionDecisionOutcome {
    pub const ALL: &'static [Self] = &[
        Self::Approved,
        Self::Denied,
        Self::TimedOut,
        Self::Cancelled,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Approved => "approved",
            Self::Denied => "denied",
            Self::TimedOut => "timed_out",
            Self::Cancelled => "cancelled",
        }
    }
}

/// Closed external-action deciders owned by `std/external_action/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnExternalActionDecider {
    #[serde(rename = "person")]
    Person,
    #[serde(rename = "remembered_rule")]
    RememberedRule,
    #[serde(rename = "user_policy")]
    UserPolicy,
    #[serde(rename = "managed_policy")]
    ManagedPolicy,
    #[serde(rename = "adversarial_reviewer")]
    AdversarialReviewer,
    #[serde(rename = "test_fixture")]
    TestFixture,
}

impl HarnExternalActionDecider {
    pub const ALL: &'static [Self] = &[
        Self::Person,
        Self::RememberedRule,
        Self::UserPolicy,
        Self::ManagedPolicy,
        Self::AdversarialReviewer,
        Self::TestFixture,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Person => "person",
            Self::RememberedRule => "remembered_rule",
            Self::UserPolicy => "user_policy",
            Self::ManagedPolicy => "managed_policy",
            Self::AdversarialReviewer => "adversarial_reviewer",
            Self::TestFixture => "test_fixture",
        }
    }
}

/// Closed external-action reconciliation statuses owned by `std/external_action/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnExternalActionReconciliationStatus {
    #[serde(rename = "not_needed")]
    NotNeeded,
    #[serde(rename = "confirmed")]
    Confirmed,
    #[serde(rename = "rejected")]
    Rejected,
    #[serde(rename = "indeterminate")]
    Indeterminate,
    #[serde(rename = "refused")]
    Refused,
}

impl HarnExternalActionReconciliationStatus {
    pub const ALL: &'static [Self] = &[
        Self::NotNeeded,
        Self::Confirmed,
        Self::Rejected,
        Self::Indeterminate,
        Self::Refused,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::NotNeeded => "not_needed",
            Self::Confirmed => "confirmed",
            Self::Rejected => "rejected",
            Self::Indeterminate => "indeterminate",
            Self::Refused => "refused",
        }
    }
}

impl HarnExternalActionActivityStatus {
    /// Whether this snapshot is a final outcome and may only replay identically.
    pub const fn is_terminal(self) -> bool {
        matches!(
            self,
            Self::Denied
                | Self::Cancelled
                | Self::TimedOut
                | Self::Confirmed
                | Self::FailedBeforeDispatch
                | Self::Rejected
        )
    }
}

impl HarnExternalActionActivityStatus {
    /// Whether a later snapshot may advance from this lifecycle status.
    pub const fn can_advance_to(self, next: Self) -> bool {
        if self.is_terminal() {
            return self as u8 == next as u8;
        }
        if next.is_terminal() {
            return true;
        }
        self.progress_rank() <= next.progress_rank()
    }

    const fn progress_rank(self) -> u8 {
        match self {
            Self::Proposed => 0,
            Self::ApprovalPending => 1,
            Self::DispatchPending => 2,
            Self::ReconciliationRequired => 3,
            _ => u8::MAX,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnExternalActionActor {
    pub kind: String,
    pub id: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnExternalActionMoney {
    pub currency: String,
    pub amount_minor: i64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnExternalActionDisclosureReceipt {
    pub recipient: String,
    pub purpose: String,
    pub field_classes: Vec<HarnExternalActionProtectedFieldClass>,
    pub source: HarnExternalActionDisclosureSource,
    pub authentication_assurance: HarnExternalActionAuthenticationAssurance,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnExternalActionError {
    pub kind: HarnExternalActionErrorKind,
    pub code: String,
    pub message: String,
    pub retryable: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnExternalActionRetryLink {
    pub schema: String,
    pub previous_action_id: String,
    pub previous_receipt_id: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnExternalActionReceiptReconciliation {
    pub attempt_id: String,
    pub previous_receipt_id: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnExternalActionReceipt {
    pub schema: String,
    pub id: String,
    pub action_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effect_fingerprint: Option<String>,
    pub intent_fingerprint: String,
    pub idempotency_key: String,
    pub provider: String,
    pub capability: String,
    pub operation: String,
    pub environment: HarnExternalActionEnvironment,
    pub adapter_id: String,
    pub outcome: HarnExternalActionOutcome,
    pub status: HarnExternalActionReceiptStatus,
    pub next_action: HarnExternalActionNextAction,
    pub dispatch_attempted: bool,
    pub recorded_at_ms: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider_action_id: Option<String>,
    pub evidence_refs: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<HarnExternalActionError>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reconciliation: Option<HarnExternalActionReceiptReconciliation>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub disclosure: Option<HarnExternalActionDisclosureReceipt>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry: Option<HarnExternalActionRetryLink>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnExternalActionPolicyEvaluation {
    pub layer: HarnExternalActionPolicyLayer,
    pub outcome: HarnExternalActionPolicyEvaluationOutcome,
    pub reason_code: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub policy_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub review: Option<HarnExternalActionDecisionReview>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnExternalActionReviewProbability {
    pub label: String,
    pub probability: serde_json::Number,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnExternalActionReviewAnswer {
    pub question_id: String,
    pub kind: String,
    pub confidence: serde_json::Number,
    pub confidence_kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub verdict: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub probability: Option<serde_json::Number>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub score: Option<serde_json::Number>,
    pub probabilities: Vec<HarnExternalActionReviewProbability>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnExternalActionDecisionReview {
    pub receipt: String,
    pub outcome: String,
    pub rule: String,
    pub applied: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub minimum_confidence: Option<serde_json::Number>,
    pub answers: Vec<HarnExternalActionReviewAnswer>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnExternalActionDecision {
    pub outcome: HarnExternalActionDecisionOutcome,
    pub decider: HarnExternalActionDecider,
    pub decided_at_ms: i64,
    pub reason_code: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub actor: Option<HarnExternalActionActor>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnExternalActionAuthorizationRecord {
    pub method: HarnExternalActionAuthorizationMethod,
    pub authentication_assurance: HarnExternalActionAuthenticationAssurance,
    pub issued_at_ms: i64,
    pub expires_at_ms: i64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnExternalActionRequester {
    pub actor: HarnExternalActionActor,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model_provider: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub run_id: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnExternalActionDispatchRecord {
    pub attempted: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub adapter_id: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnExternalActionReconciliationRecord {
    pub attempted: bool,
    pub status: HarnExternalActionReconciliationStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub attempt_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub previous_receipt_id: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnExternalActionActivityRecord {
    pub schema: String,
    pub kind: HarnActivityKind,
    pub id: String,
    pub action_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effect_fingerprint: Option<String>,
    pub intent_fingerprint: String,
    pub provider: String,
    pub capability: String,
    pub operation: String,
    pub environment: HarnExternalActionEnvironment,
    pub summary: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub external_spend: Option<HarnExternalActionMoney>,
    pub status: HarnExternalActionActivityStatus,
    pub updated_at_ms: i64,
    pub requester: HarnExternalActionRequester,
    pub policy_evaluations: Vec<HarnExternalActionPolicyEvaluation>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub decision: Option<HarnExternalActionDecision>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub authorization: Option<HarnExternalActionAuthorizationRecord>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub disclosure: Option<HarnExternalActionDisclosureReceipt>,
    pub dispatch: HarnExternalActionDispatchRecord,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reconciliation: Option<HarnExternalActionReconciliationRecord>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub receipt: Option<HarnExternalActionReceipt>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry: Option<HarnExternalActionRetryLink>,
}

/// Closed activity kinds owned by `std/activity/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnActivityKind {
    #[serde(rename = "external_action")]
    ExternalAction,
    #[serde(rename = "tool_permission")]
    ToolPermission,
}

impl HarnActivityKind {
    pub const ALL: &'static [Self] = &[Self::ExternalAction, Self::ToolPermission];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::ExternalAction => "external_action",
            Self::ToolPermission => "tool_permission",
        }
    }
}

/// Closed tool permission outcomes owned by `std/activity/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnToolPermissionOutcome {
    #[serde(rename = "approved")]
    Approved,
    #[serde(rename = "denied")]
    Denied,
    #[serde(rename = "timed_out")]
    TimedOut,
    #[serde(rename = "cancelled")]
    Cancelled,
}

impl HarnToolPermissionOutcome {
    pub const ALL: &'static [Self] = &[
        Self::Approved,
        Self::Denied,
        Self::TimedOut,
        Self::Cancelled,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Approved => "approved",
            Self::Denied => "denied",
            Self::TimedOut => "timed_out",
            Self::Cancelled => "cancelled",
        }
    }
}

/// Closed tool permission deciders owned by `std/activity/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnToolPermissionDecider {
    #[serde(rename = "person")]
    Person,
    #[serde(rename = "remembered_rule")]
    RememberedRule,
    #[serde(rename = "user_policy")]
    UserPolicy,
    #[serde(rename = "managed_policy")]
    ManagedPolicy,
    #[serde(rename = "runtime_policy")]
    RuntimePolicy,
    #[serde(rename = "host_unavailable")]
    HostUnavailable,
    #[serde(rename = "auto_reviewer")]
    AutoReviewer,
}

impl HarnToolPermissionDecider {
    pub const ALL: &'static [Self] = &[
        Self::Person,
        Self::RememberedRule,
        Self::UserPolicy,
        Self::ManagedPolicy,
        Self::RuntimePolicy,
        Self::HostUnavailable,
        Self::AutoReviewer,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Person => "person",
            Self::RememberedRule => "remembered_rule",
            Self::UserPolicy => "user_policy",
            Self::ManagedPolicy => "managed_policy",
            Self::RuntimePolicy => "runtime_policy",
            Self::HostUnavailable => "host_unavailable",
            Self::AutoReviewer => "auto_reviewer",
        }
    }
}

/// Closed tool permission policy layers owned by `std/activity/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnToolPermissionPolicyLayer {
    #[serde(rename = "user_policy")]
    UserPolicy,
    #[serde(rename = "managed_policy")]
    ManagedPolicy,
    #[serde(rename = "runtime_policy")]
    RuntimePolicy,
    #[serde(rename = "remembered_rule")]
    RememberedRule,
}

impl HarnToolPermissionPolicyLayer {
    pub const ALL: &'static [Self] = &[
        Self::UserPolicy,
        Self::ManagedPolicy,
        Self::RuntimePolicy,
        Self::RememberedRule,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::UserPolicy => "user_policy",
            Self::ManagedPolicy => "managed_policy",
            Self::RuntimePolicy => "runtime_policy",
            Self::RememberedRule => "remembered_rule",
        }
    }
}

/// Closed tool permission policy outcomes owned by `std/activity/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnToolPermissionPolicyOutcome {
    #[serde(rename = "allowed")]
    Allowed,
    #[serde(rename = "denied")]
    Denied,
    #[serde(rename = "approval_required")]
    ApprovalRequired,
    #[serde(rename = "unavailable")]
    Unavailable,
}

impl HarnToolPermissionPolicyOutcome {
    pub const ALL: &'static [Self] = &[
        Self::Allowed,
        Self::Denied,
        Self::ApprovalRequired,
        Self::Unavailable,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Allowed => "allowed",
            Self::Denied => "denied",
            Self::ApprovalRequired => "approval_required",
            Self::Unavailable => "unavailable",
        }
    }
}

/// Closed tool permission grant scopes owned by `std/activity/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnToolPermissionGrantScope {
    #[serde(rename = "once")]
    Once,
    #[serde(rename = "session")]
    Session,
}

impl HarnToolPermissionGrantScope {
    pub const ALL: &'static [Self] = &[Self::Once, Self::Session];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Once => "once",
            Self::Session => "session",
        }
    }
}

/// Closed tool permission grant expiries owned by `std/activity/vocabulary`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnToolPermissionGrantExpiry {
    #[serde(rename = "after_dispatch")]
    AfterDispatch,
    #[serde(rename = "session_end")]
    SessionEnd,
}

impl HarnToolPermissionGrantExpiry {
    pub const ALL: &'static [Self] = &[Self::AfterDispatch, Self::SessionEnd];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::AfterDispatch => "after_dispatch",
            Self::SessionEnd => "session_end",
        }
    }
}

/// Closed ACP tool kinds owned by Harn's tool annotation registry.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnACPToolKind {
    #[serde(rename = "read")]
    Read,
    #[serde(rename = "edit")]
    Edit,
    #[serde(rename = "delete")]
    Delete,
    #[serde(rename = "move")]
    Move,
    #[serde(rename = "search")]
    Search,
    #[serde(rename = "execute")]
    Execute,
    #[serde(rename = "think")]
    Think,
    #[serde(rename = "fetch")]
    Fetch,
    #[serde(rename = "other")]
    Other,
}

impl HarnACPToolKind {
    pub const ALL: &'static [Self] = &[
        Self::Read,
        Self::Edit,
        Self::Delete,
        Self::Move,
        Self::Search,
        Self::Execute,
        Self::Think,
        Self::Fetch,
        Self::Other,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Read => "read",
            Self::Edit => "edit",
            Self::Delete => "delete",
            Self::Move => "move",
            Self::Search => "search",
            Self::Execute => "execute",
            Self::Think => "think",
            Self::Fetch => "fetch",
            Self::Other => "other",
        }
    }
}

/// Closed side-effect levels owned by Harn's tool annotation registry.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnSideEffectLevel {
    #[serde(rename = "none")]
    None,
    #[serde(rename = "read_only")]
    ReadOnly,
    #[serde(rename = "workspace_write")]
    WorkspaceWrite,
    #[serde(rename = "process_exec")]
    ProcessExec,
    #[serde(rename = "network_read")]
    NetworkRead,
    #[serde(rename = "network")]
    Network,
    #[serde(rename = "desktop_control")]
    DesktopControl,
}

impl HarnSideEffectLevel {
    pub const ALL: &'static [Self] = &[
        Self::None,
        Self::ReadOnly,
        Self::WorkspaceWrite,
        Self::ProcessExec,
        Self::NetworkRead,
        Self::Network,
        Self::DesktopControl,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::ReadOnly => "read_only",
            Self::WorkspaceWrite => "workspace_write",
            Self::ProcessExec => "process_exec",
            Self::NetworkRead => "network_read",
            Self::Network => "network",
            Self::DesktopControl => "desktop_control",
        }
    }
}

/// Closed completion-evidence roles owned by Harn's tool annotation registry.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnCompletionEvidenceRole {
    #[serde(rename = "observation")]
    Observation,
    #[serde(rename = "mutation")]
    Mutation,
    #[serde(rename = "verification")]
    Verification,
}

impl HarnCompletionEvidenceRole {
    pub const ALL: &'static [Self] = &[Self::Observation, Self::Mutation, Self::Verification];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Observation => "observation",
            Self::Mutation => "mutation",
            Self::Verification => "verification",
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnToolArgSchema {
    #[serde(default)]
    pub path_params: Vec<String>,
    #[serde(default)]
    pub dependency_key_params: Vec<String>,
    #[serde(default)]
    pub dependency_range_params: Vec<std::collections::BTreeMap<String, String>>,
    #[serde(default)]
    pub arg_aliases: std::collections::BTreeMap<String, String>,
    #[serde(default)]
    pub required: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnToolAnnotations {
    pub kind: HarnACPToolKind,
    pub side_effect_level: HarnSideEffectLevel,
    pub arg_schema: HarnToolArgSchema,
    pub capabilities: std::collections::BTreeMap<String, Vec<String>>,
    pub emits_artifacts: bool,
    pub result_readers: Vec<String>,
    pub inline_result: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub completion_evidence_role: Option<HarnCompletionEvidenceRole>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "destructiveHint")]
    pub destructive_hint: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "idempotentHint")]
    pub idempotent_hint: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "openWorldHint")]
    pub open_world_hint: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "readOnlyHint")]
    pub read_only_hint: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnToolPermissionScope {
    pub tool_kind: HarnACPToolKind,
    pub side_effect: HarnSideEffectLevel,
    pub capabilities: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnToolPermissionPolicyEvidence {
    pub layer: HarnToolPermissionPolicyLayer,
    pub outcome: HarnToolPermissionPolicyOutcome,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rule_id: Option<String>,
    pub risk_labels: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnToolPermissionDecisionMetadata {
    pub schema: String,
    pub outcome: HarnToolPermissionOutcome,
    pub decider: HarnToolPermissionDecider,
    pub policy_evaluations: Vec<HarnToolPermissionPolicyEvidence>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub grant_scope: Option<HarnToolPermissionGrantScope>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnToolPermissionGrantEvidence {
    pub scope: HarnToolPermissionGrantScope,
    pub expires: HarnToolPermissionGrantExpiry,
    pub reusable: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnToolPermissionRequester {
    pub session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model_provider: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model_id: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnToolPermissionActivityRecord {
    pub schema: String,
    pub kind: HarnActivityKind,
    pub id: String,
    pub request_id: String,
    pub tool_name: String,
    pub scope: HarnToolPermissionScope,
    pub outcome: HarnToolPermissionOutcome,
    pub decider: HarnToolPermissionDecider,
    pub policy_evaluations: Vec<HarnToolPermissionPolicyEvidence>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub grant: Option<HarnToolPermissionGrantEvidence>,
    pub requester: HarnToolPermissionRequester,
    pub occurred_at_ms: u64,
}

/// Closed connector-setup stages owned by `std/connectors/setup`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnConnectorSetupStage {
    #[serde(rename = "resolving")]
    Resolving,
    #[serde(rename = "opening_browser")]
    OpeningBrowser,
    #[serde(rename = "waiting_for_user")]
    WaitingForUser,
    #[serde(rename = "exchanging")]
    Exchanging,
    #[serde(rename = "storing")]
    Storing,
    #[serde(rename = "validating")]
    Validating,
    #[serde(rename = "ready")]
    Ready,
}

impl HarnConnectorSetupStage {
    pub const ALL: &'static [Self] = &[
        Self::Resolving,
        Self::OpeningBrowser,
        Self::WaitingForUser,
        Self::Exchanging,
        Self::Storing,
        Self::Validating,
        Self::Ready,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Resolving => "resolving",
            Self::OpeningBrowser => "opening_browser",
            Self::WaitingForUser => "waiting_for_user",
            Self::Exchanging => "exchanging",
            Self::Storing => "storing",
            Self::Validating => "validating",
            Self::Ready => "ready",
        }
    }
}

/// Closed connector-setup statuses owned by `std/connectors/setup`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnConnectorSetupStatus {
    #[serde(rename = "in_progress")]
    InProgress,
    #[serde(rename = "succeeded")]
    Succeeded,
    #[serde(rename = "failed")]
    Failed,
    #[serde(rename = "cancelled")]
    Cancelled,
    #[serde(rename = "timed_out")]
    TimedOut,
}

impl HarnConnectorSetupStatus {
    pub const ALL: &'static [Self] = &[
        Self::InProgress,
        Self::Succeeded,
        Self::Failed,
        Self::Cancelled,
        Self::TimedOut,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::InProgress => "in_progress",
            Self::Succeeded => "succeeded",
            Self::Failed => "failed",
            Self::Cancelled => "cancelled",
            Self::TimedOut => "timed_out",
        }
    }
}

/// Closed connector-setup interactions owned by `std/connectors/setup`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnConnectorSetupInteraction {
    #[serde(rename = "none")]
    None,
    #[serde(rename = "browser")]
    Browser,
    #[serde(rename = "secret_entry")]
    SecretEntry,
    #[serde(rename = "user_code")]
    UserCode,
}

impl HarnConnectorSetupInteraction {
    pub const ALL: &'static [Self] =
        &[Self::None, Self::Browser, Self::SecretEntry, Self::UserCode];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::Browser => "browser",
            Self::SecretEntry => "secret_entry",
            Self::UserCode => "user_code",
        }
    }
}

/// Closed connector-setup configuration fields owned by `std/connectors/setup`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnConnectorSetupConfigurationField {
    #[serde(rename = "oauth_client_id")]
    OauthClientId,
}

impl HarnConnectorSetupConfigurationField {
    pub const ALL: &'static [Self] = &[Self::OauthClientId];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::OauthClientId => "oauth_client_id",
        }
    }
}

/// Closed connector-setup error codes owned by `std/connectors/setup`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HarnConnectorSetupErrorCode {
    #[serde(rename = "connector_unavailable")]
    ConnectorUnavailable,
    #[serde(rename = "configuration_missing")]
    ConfigurationMissing,
    #[serde(rename = "browser_open_failed")]
    BrowserOpenFailed,
    #[serde(rename = "callback_timeout")]
    CallbackTimeout,
    #[serde(rename = "user_denied")]
    UserDenied,
    #[serde(rename = "state_mismatch")]
    StateMismatch,
    #[serde(rename = "token_exchange_failed")]
    TokenExchangeFailed,
    #[serde(rename = "credential_store_failed")]
    CredentialStoreFailed,
    #[serde(rename = "validation_failed")]
    ValidationFailed,
    #[serde(rename = "cancelled")]
    Cancelled,
    #[serde(rename = "unknown")]
    Unknown,
}

impl HarnConnectorSetupErrorCode {
    pub const ALL: &'static [Self] = &[
        Self::ConnectorUnavailable,
        Self::ConfigurationMissing,
        Self::BrowserOpenFailed,
        Self::CallbackTimeout,
        Self::UserDenied,
        Self::StateMismatch,
        Self::TokenExchangeFailed,
        Self::CredentialStoreFailed,
        Self::ValidationFailed,
        Self::Cancelled,
        Self::Unknown,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::ConnectorUnavailable => "connector_unavailable",
            Self::ConfigurationMissing => "configuration_missing",
            Self::BrowserOpenFailed => "browser_open_failed",
            Self::CallbackTimeout => "callback_timeout",
            Self::UserDenied => "user_denied",
            Self::StateMismatch => "state_mismatch",
            Self::TokenExchangeFailed => "token_exchange_failed",
            Self::CredentialStoreFailed => "credential_store_failed",
            Self::ValidationFailed => "validation_failed",
            Self::Cancelled => "cancelled",
            Self::Unknown => "unknown",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnConnectorSetupEvent {
    pub schema: String,
    pub sequence: u64,
    pub connector: String,
    pub stage: HarnConnectorSetupStage,
    pub status: HarnConnectorSetupStatus,
    pub interaction: HarnConnectorSetupInteraction,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error_code: Option<HarnConnectorSetupErrorCode>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recovery: Option<String>,
}

/// Closed collaborative plan-comment lifecycle.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HarnPlanCommentState {
    Open,
    Addressed,
    Resolved,
    Reopened,
}

/// Closed executable-plan approval lifecycle.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HarnPlanApprovalState {
    Unrequested,
    Requested,
    Approved,
    Rejected,
}

/// Typed mutation that produced an immutable plan revision.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum HarnPlanRevisionOperation {
    Create {
        event_id: String,
    },
    Edit {
        event_id: String,
    },
    Comment {
        event_id: String,
        comment_id: String,
    },
    CommentState {
        event_id: String,
        comment_id: String,
        state: HarnPlanCommentState,
    },
}

/// Closed ACP permission-option vocabulary.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ACPPermissionOptionKind {
    AllowOnce,
    AllowAlways,
    RejectOnce,
    RejectAlways,
}

/// One option offered by `session/request_permission`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ACPPermissionOption {
    pub option_id: String,
    pub name: String,
    pub kind: ACPPermissionOptionKind,
}

/// Canonical ACP tool-call fields carried by a permission request.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ACPPermissionToolCall {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_update: Option<String>,
    pub tool_call_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub content: Option<Vec<Value>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub raw_input: Option<Value>,
    #[serde(default, rename = "_meta", skip_serializing_if = "Option::is_none")]
    pub meta: Option<Value>,
}

/// Params for the ACP `session/request_permission` client request.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ACPSessionRequestPermissionParams {
    pub session_id: String,
    pub tool_call: ACPPermissionToolCall,
    pub options: Vec<ACPPermissionOption>,
}
