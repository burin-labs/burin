
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnPlanTextRange {
    pub start: usize,
    pub end: usize,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnPlanCommentAnchor {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quoted_text: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub range: Option<HarnPlanTextRange>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub step_id: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnPlanComment {
    pub comment_id: String,
    pub anchor: HarnPlanCommentAnchor,
    pub body: String,
    pub state: HarnPlanCommentState,
    pub author: HarnPlanAuthor,
    pub created_at: String,
    pub updated_at: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnPlanCommentResolutionReceipt {
    pub receipt_id: String,
    pub comment_id: String,
    pub input_revision_id: String,
    pub output_revision_id: String,
    pub agent_run_id: String,
    pub event_id: String,
    pub created_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub explanation: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnPlanDocument {
    #[serde(rename = "_type")]
    pub type_name: String,
    pub schema_version: String,
    pub document_id: String,
    pub current_revision: HarnPlanRevision,
    pub comments: Vec<HarnPlanComment>,
    pub resolution_receipts: Vec<HarnPlanCommentResolutionReceipt>,
    pub created_at: String,
    pub updated_at: String,
}
/// Value-free inference admission vocabulary owned by harn_vm.
/// Open vocabulary: unit variants are the values this binding was generated from, and `Unrecognized` carries any other string verbatim so a newer Harn never breaks an older consumer.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(from = "String", into = "String")]
pub enum HarnProviderEndpointConfigurationError {
    InvalidUrl,
    NotAbsoluteHttp,
    /// A wire value outside the vocabulary this binding was generated from. Preserved verbatim.
    Unrecognized(String),
}

impl HarnProviderEndpointConfigurationError {
    /// Every value this binding was generated from, in wire order.
    /// Excludes the `Unrecognized` escape.
    pub const KNOWN: &'static [Self] = &[Self::InvalidUrl, Self::NotAbsoluteHttp];

    /// The JSON wire string for this value.
    pub fn as_str(&self) -> &str {
        match self {
            Self::InvalidUrl => "invalid_url",
            Self::NotAbsoluteHttp => "not_absolute_http",
            Self::Unrecognized(value) => value.as_str(),
        }
    }

    /// Parse a wire string. An unrecognized value is preserved rather than rejected.
    pub fn from_wire(value: &str) -> Self {
        match value {
            "invalid_url" => Self::InvalidUrl,
            "not_absolute_http" => Self::NotAbsoluteHttp,
            other => Self::Unrecognized(other.to_string()),
        }
    }

    /// Whether this value is part of the vocabulary this binding was generated from.
    pub fn is_known(&self) -> bool {
        !matches!(self, Self::Unrecognized(_))
    }
}

impl From<String> for HarnProviderEndpointConfigurationError {
    fn from(value: String) -> Self {
        Self::from_wire(&value)
    }
}

impl From<HarnProviderEndpointConfigurationError> for String {
    fn from(value: HarnProviderEndpointConfigurationError) -> Self {
        value.as_str().to_string()
    }
}

impl std::fmt::Display for HarnProviderEndpointConfigurationError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Value-free inference admission vocabulary owned by harn_vm.
/// Open vocabulary: unit variants are the values this binding was generated from, and `Unrecognized` carries any other string verbatim so a newer Harn never breaks an older consumer.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(from = "String", into = "String")]
pub enum HarnMachineSpendPeriod {
    Day,
    Month,
    Lifetime,
    /// A wire value outside the vocabulary this binding was generated from. Preserved verbatim.
    Unrecognized(String),
}

impl HarnMachineSpendPeriod {
    /// Every value this binding was generated from, in wire order.
    /// Excludes the `Unrecognized` escape.
    pub const KNOWN: &'static [Self] = &[Self::Day, Self::Month, Self::Lifetime];

    /// The JSON wire string for this value.
    pub fn as_str(&self) -> &str {
        match self {
            Self::Day => "day",
            Self::Month => "month",
            Self::Lifetime => "lifetime",
            Self::Unrecognized(value) => value.as_str(),
        }
    }

    /// Parse a wire string. An unrecognized value is preserved rather than rejected.
    pub fn from_wire(value: &str) -> Self {
        match value {
            "day" => Self::Day,
            "month" => Self::Month,
            "lifetime" => Self::Lifetime,
            other => Self::Unrecognized(other.to_string()),
        }
    }

    /// Whether this value is part of the vocabulary this binding was generated from.
    pub fn is_known(&self) -> bool {
        !matches!(self, Self::Unrecognized(_))
    }
}

impl From<String> for HarnMachineSpendPeriod {
    fn from(value: String) -> Self {
        Self::from_wire(&value)
    }
}

impl From<HarnMachineSpendPeriod> for String {
    fn from(value: HarnMachineSpendPeriod) -> Self {
        value.as_str().to_string()
    }
}

impl std::fmt::Display for HarnMachineSpendPeriod {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Value-free inference admission vocabulary owned by harn_vm.
/// Open vocabulary: unit variants are the values this binding was generated from, and `Unrecognized` carries any other string verbatim so a newer Harn never breaks an older consumer.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(from = "String", into = "String")]
pub enum HarnInferenceAdmissionStatus {
    Admitted,
    Denied,
    Unknown,
    /// A wire value outside the vocabulary this binding was generated from. Preserved verbatim.
    Unrecognized(String),
}

impl HarnInferenceAdmissionStatus {
    /// Every value this binding was generated from, in wire order.
    /// Excludes the `Unrecognized` escape.
    pub const KNOWN: &'static [Self] = &[Self::Admitted, Self::Denied, Self::Unknown];

    /// The JSON wire string for this value.
    pub fn as_str(&self) -> &str {
        match self {
            Self::Admitted => "admitted",
            Self::Denied => "denied",
            Self::Unknown => "unknown",
            Self::Unrecognized(value) => value.as_str(),
        }
    }

    /// Parse a wire string. An unrecognized value is preserved rather than rejected.
    pub fn from_wire(value: &str) -> Self {
        match value {
            "admitted" => Self::Admitted,
            "denied" => Self::Denied,
            "unknown" => Self::Unknown,
            other => Self::Unrecognized(other.to_string()),
        }
    }

    /// Whether this value is part of the vocabulary this binding was generated from.
    pub fn is_known(&self) -> bool {
        !matches!(self, Self::Unrecognized(_))
    }
}

impl From<String> for HarnInferenceAdmissionStatus {
    fn from(value: String) -> Self {
        Self::from_wire(&value)
    }
}

impl From<HarnInferenceAdmissionStatus> for String {
    fn from(value: HarnInferenceAdmissionStatus) -> Self {
        value.as_str().to_string()
    }
}

impl std::fmt::Display for HarnInferenceAdmissionStatus {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Value-free inference admission vocabulary owned by harn_vm.
/// Open vocabulary: unit variants are the values this binding was generated from, and `Unrecognized` carries any other string verbatim so a newer Harn never breaks an older consumer.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(from = "String", into = "String")]
pub enum HarnInferenceAdmissionReach {
    LocalOnly,
    HostedOpenWeight,
    AnyHosted,
    /// A wire value outside the vocabulary this binding was generated from. Preserved verbatim.
    Unrecognized(String),
}

impl HarnInferenceAdmissionReach {
    /// Every value this binding was generated from, in wire order.
    /// Excludes the `Unrecognized` escape.
    pub const KNOWN: &'static [Self] = &[Self::LocalOnly, Self::HostedOpenWeight, Self::AnyHosted];

    /// The JSON wire string for this value.
    pub fn as_str(&self) -> &str {
        match self {
            Self::LocalOnly => "local_only",
            Self::HostedOpenWeight => "hosted_open_weight",
            Self::AnyHosted => "any_hosted",
            Self::Unrecognized(value) => value.as_str(),
        }
    }

    /// Parse a wire string. An unrecognized value is preserved rather than rejected.
    pub fn from_wire(value: &str) -> Self {
        match value {
            "local_only" => Self::LocalOnly,
            "hosted_open_weight" => Self::HostedOpenWeight,
            "any_hosted" => Self::AnyHosted,
            other => Self::Unrecognized(other.to_string()),
        }
    }

    /// Whether this value is part of the vocabulary this binding was generated from.
    pub fn is_known(&self) -> bool {
        !matches!(self, Self::Unrecognized(_))
    }
}

impl From<String> for HarnInferenceAdmissionReach {
    fn from(value: String) -> Self {
        Self::from_wire(&value)
    }
}

impl From<HarnInferenceAdmissionReach> for String {
    fn from(value: HarnInferenceAdmissionReach) -> Self {
        value.as_str().to_string()
    }
}

impl std::fmt::Display for HarnInferenceAdmissionReach {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Value-free inference admission vocabulary owned by harn_vm.
/// Open vocabulary: unit variants are the values this binding was generated from, and `Unrecognized` carries any other string verbatim so a newer Harn never breaks an older consumer.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(from = "String", into = "String")]
pub enum HarnInferenceAdmissionDataPosture {
    Default,
    StrictestAvailable,
    /// A wire value outside the vocabulary this binding was generated from. Preserved verbatim.
    Unrecognized(String),
}

impl HarnInferenceAdmissionDataPosture {
    /// Every value this binding was generated from, in wire order.
    /// Excludes the `Unrecognized` escape.
    pub const KNOWN: &'static [Self] = &[Self::Default, Self::StrictestAvailable];

    /// The JSON wire string for this value.
    pub fn as_str(&self) -> &str {
        match self {
            Self::Default => "default",
            Self::StrictestAvailable => "strictest_available",
            Self::Unrecognized(value) => value.as_str(),
        }
    }

    /// Parse a wire string. An unrecognized value is preserved rather than rejected.
    pub fn from_wire(value: &str) -> Self {
        match value {
            "default" => Self::Default,
            "strictest_available" => Self::StrictestAvailable,
            other => Self::Unrecognized(other.to_string()),
        }
    }

    /// Whether this value is part of the vocabulary this binding was generated from.
    pub fn is_known(&self) -> bool {
        !matches!(self, Self::Unrecognized(_))
    }
}

impl From<String> for HarnInferenceAdmissionDataPosture {
    fn from(value: String) -> Self {
        Self::from_wire(&value)
    }
}

impl From<HarnInferenceAdmissionDataPosture> for String {
    fn from(value: HarnInferenceAdmissionDataPosture) -> Self {
        value.as_str().to_string()
    }
}

impl std::fmt::Display for HarnInferenceAdmissionDataPosture {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Value-free inference admission vocabulary owned by harn_vm.
/// Open vocabulary: unit variants are the values this binding was generated from, and `Unrecognized` carries any other string verbatim so a newer Harn never breaks an older consumer.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(from = "String", into = "String")]
pub enum HarnNoTrainingRequirement {
    BillingEnabled,
    ContributorSharingDisabled,
    /// A wire value outside the vocabulary this binding was generated from. Preserved verbatim.
    Unrecognized(String),
}

impl HarnNoTrainingRequirement {
    /// Every value this binding was generated from, in wire order.
    /// Excludes the `Unrecognized` escape.
    pub const KNOWN: &'static [Self] = &[Self::BillingEnabled, Self::ContributorSharingDisabled];

    /// The JSON wire string for this value.
    pub fn as_str(&self) -> &str {
        match self {
            Self::BillingEnabled => "billing_enabled",
            Self::ContributorSharingDisabled => "contributor_sharing_disabled",
            Self::Unrecognized(value) => value.as_str(),
        }
    }

    /// Parse a wire string. An unrecognized value is preserved rather than rejected.
    pub fn from_wire(value: &str) -> Self {
        match value {
            "billing_enabled" => Self::BillingEnabled,
            "contributor_sharing_disabled" => Self::ContributorSharingDisabled,
            other => Self::Unrecognized(other.to_string()),
        }
    }

    /// Whether this value is part of the vocabulary this binding was generated from.
    pub fn is_known(&self) -> bool {
        !matches!(self, Self::Unrecognized(_))
    }
}

impl From<String> for HarnNoTrainingRequirement {
    fn from(value: String) -> Self {
        Self::from_wire(&value)
    }
}

impl From<HarnNoTrainingRequirement> for String {
    fn from(value: HarnNoTrainingRequirement) -> Self {
        value.as_str().to_string()
    }
}

impl std::fmt::Display for HarnNoTrainingRequirement {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Value-free inference admission vocabulary owned by harn_vm.
/// Open vocabulary: unit variants are the values this binding was generated from, and `Unrecognized` carries any other string verbatim so a newer Harn never breaks an older consumer.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(from = "String", into = "String")]
pub enum HarnInferenceAdmissionDataControlsOutcome {
    NotRequested,
    Applied,
    NoControlAvailable,
    ProviderUnresearched,
    /// A wire value outside the vocabulary this binding was generated from. Preserved verbatim.
    Unrecognized(String),
}

impl HarnInferenceAdmissionDataControlsOutcome {
    /// Every value this binding was generated from, in wire order.
    /// Excludes the `Unrecognized` escape.
    pub const KNOWN: &'static [Self] = &[
        Self::NotRequested,
        Self::Applied,
        Self::NoControlAvailable,
        Self::ProviderUnresearched,
    ];

    /// The JSON wire string for this value.
    pub fn as_str(&self) -> &str {
        match self {
            Self::NotRequested => "not_requested",
            Self::Applied => "applied",
            Self::NoControlAvailable => "no_control_available",
            Self::ProviderUnresearched => "provider_unresearched",
            Self::Unrecognized(value) => value.as_str(),
        }
    }

    /// Parse a wire string. An unrecognized value is preserved rather than rejected.
    pub fn from_wire(value: &str) -> Self {
        match value {
            "not_requested" => Self::NotRequested,
            "applied" => Self::Applied,
            "no_control_available" => Self::NoControlAvailable,
            "provider_unresearched" => Self::ProviderUnresearched,
            other => Self::Unrecognized(other.to_string()),
        }
    }

    /// Whether this value is part of the vocabulary this binding was generated from.
    pub fn is_known(&self) -> bool {
        !matches!(self, Self::Unrecognized(_))
    }
}

impl From<String> for HarnInferenceAdmissionDataControlsOutcome {
    fn from(value: String) -> Self {
        Self::from_wire(&value)
    }
}

impl From<HarnInferenceAdmissionDataControlsOutcome> for String {
    fn from(value: HarnInferenceAdmissionDataControlsOutcome) -> Self {
        value.as_str().to_string()
    }
}

impl std::fmt::Display for HarnInferenceAdmissionDataControlsOutcome {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Value-free inference admission vocabulary owned by harn_vm.
/// Open vocabulary: unit variants are the values this binding was generated from, and `Unrecognized` carries any other string verbatim so a newer Harn never breaks an older consumer.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(from = "String", into = "String")]
pub enum HarnInferenceAdmissionDataControlsRefusal {
    TrainingWithoutControl,
    /// A wire value outside the vocabulary this binding was generated from. Preserved verbatim.
    Unrecognized(String),
}

impl HarnInferenceAdmissionDataControlsRefusal {
    /// Every value this binding was generated from, in wire order.
    /// Excludes the `Unrecognized` escape.
    pub const KNOWN: &'static [Self] = &[Self::TrainingWithoutControl];

    /// The JSON wire string for this value.
    pub fn as_str(&self) -> &str {
        match self {
            Self::TrainingWithoutControl => "training_without_control",
            Self::Unrecognized(value) => value.as_str(),
        }
    }

    /// Parse a wire string. An unrecognized value is preserved rather than rejected.
    pub fn from_wire(value: &str) -> Self {
        match value {
            "training_without_control" => Self::TrainingWithoutControl,
            other => Self::Unrecognized(other.to_string()),
        }
    }

    /// Whether this value is part of the vocabulary this binding was generated from.
    pub fn is_known(&self) -> bool {
        !matches!(self, Self::Unrecognized(_))
    }
}

impl From<String> for HarnInferenceAdmissionDataControlsRefusal {
    fn from(value: String) -> Self {
        Self::from_wire(&value)
    }
}

impl From<HarnInferenceAdmissionDataControlsRefusal> for String {
    fn from(value: HarnInferenceAdmissionDataControlsRefusal) -> Self {
        value.as_str().to_string()
    }
}

impl std::fmt::Display for HarnInferenceAdmissionDataControlsRefusal {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnMachineSpendExhaustion {
    pub period: HarnMachineSpendPeriod,
    pub limit_microusd: i64,
    pub reserved_microusd: i64,
    pub remaining_microusd: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reset_at_unix_ms: Option<i64>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnInferenceAdmissionBoundary {
    pub reach: HarnInferenceAdmissionReach,
    pub allow_training_discounts: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnInferenceAdmissionRequest {
    pub provider: String,
    pub model: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub boundary: Option<HarnInferenceAdmissionBoundary>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data_controls: Option<HarnInferenceAdmissionDataPosture>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnInferenceAdmissionSnapshot {
    pub schema: String,
    pub provider: String,
    pub model: String,
    pub status: HarnInferenceAdmissionStatus,
    pub training_control_planned: bool,
    pub data_posture: HarnInferenceAdmissionDataPosture,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account_confirmation_applied: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data_controls_note: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data_controls_outcome: Option<HarnInferenceAdmissionDataControlsOutcome>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data_controls_refusal: Option<HarnInferenceAdmissionDataControlsRefusal>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effective_boundary: Option<HarnInferenceAdmissionBoundary>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub governing_rule: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub local_runtime: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub open_weight: Option<bool>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub required_account_facts: Vec<HarnNoTrainingRequirement>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub training_default: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnProviderAccountAttestation {
    pub provider: String,
    pub credential_fingerprint: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub billing_enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub contributor_sharing_enabled: Option<bool>,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCanonicalSessionBoundary {
    pub schema: String,
    pub session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub event_id: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub record_hash: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCanonicalHistoryPosition {
    pub source_event_id: String,
    pub origin_session_id: String,
    pub before_boundary: HarnCanonicalSessionBoundary,
    pub boundary: HarnCanonicalSessionBoundary,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCanonicalHistoryBoundaries {
    pub tip: HarnCanonicalSessionBoundary,
    pub positions: Vec<HarnCanonicalHistoryPosition>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnACPPromptCorrelation {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "messageId")]
    pub message_id: Option<String>,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnACPSessionContinuation {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub continuation: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnProviderUsage {
    pub run_id: String,
    pub parent_session_id: String,
    pub lineage_known: bool,
    pub input_tokens: i64,
    pub output_tokens: i64,
    pub cache_read_tokens: i64,
    pub cache_write_tokens: i64,
    pub provider_call_count: i64,
    pub unpriced_calls: i64,
    pub usage_unknown_calls: i64,
    pub known_cost_usd: serde_json::Number,
    pub cost_usd: Option<serde_json::Number>,
    pub reported_cache: Option<HarnReportedCacheTotals>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnReportedCacheTotals {
    pub reported_calls: i64,
    pub read_reported_calls: i64,
    pub write_reported_calls: i64,
    pub read_tokens: i64,
    pub write_tokens: i64,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
pub enum HarnAgentsTaskStatus {
    Submitted,
    Working,
    InputRequired,
    AuthRequired,
    Completed,
    Failed,
    Canceled,
}

impl HarnAgentsTaskStatus {
    pub fn is_terminal(self) -> bool {
        matches!(self, Self::Completed | Self::Failed | Self::Canceled)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentsEventProjection {
    pub id: String,
    pub object: String,
    pub event: String,
    pub payload: std::collections::BTreeMap<String, Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub task_id: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventAnchorChanged {
    pub previous: Value,
    pub current: Value,
    #[serde(rename = "carryTranscript")]
    pub carry_transcript: bool,
    pub compacted: bool,
    pub reason: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventBoundaryFailure {
    pub boundary: String,
    #[serde(rename = "failureKind")]
    pub failure_kind: String,
    pub owner: String,
    pub detail: String,
    #[serde(rename = "droppedCount")]
    pub dropped_count: u64,
    #[serde(rename = "droppedBytes")]
    pub dropped_bytes: u64,
    pub unreported: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub excerpt: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventBudgetCircuitBreaker {
    #[serde(rename = "breakerKind")]
    pub breaker_kind: String,
    #[serde(rename = "consecutiveCount")]
    pub consecutive_count: u64,
    #[serde(rename = "pausedForMs")]
    pub paused_for_ms: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventBudgetExhausted {
    #[serde(rename = "maxIterations")]
    pub max_iterations: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "budgetKind")]
    pub budget_kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "costUsd")]
    pub cost_usd: Option<serde_json::Number>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "headroomUsd")]
    pub headroom_usd: Option<serde_json::Number>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub iteration: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "limitValue")]
    pub limit_value: Option<serde_json::Number>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "projectedCostUsd")]
    pub projected_cost_usd: Option<serde_json::Number>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "projectedInputTokens")]
    pub projected_input_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "projectedOutputTokens")]
    pub projected_output_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "projectionBasis")]
    pub projection_basis: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "sessionCostUsd")]
    pub session_cost_usd: Option<serde_json::Number>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "wallClockMs")]
    pub wall_clock_ms: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventCapabilityGap {
    pub level: String,
    pub capability: String,
    pub provider: String,
    pub model: String,
    #[serde(rename = "fallbackToolFormat")]
    pub fallback_tool_format: String,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "requestedToolFormat")]
    pub requested_tool_format: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventCodeLibrarianQueryNlFallback {
    #[serde(rename = "attemptedCypher")]
    pub attempted_cypher: Option<String>,
    #[serde(rename = "mctsDepth")]
    pub mcts_depth: u64,
    #[serde(rename = "mctsExpansions")]
    pub mcts_expansions: u64,
    #[serde(rename = "resultCount")]
    pub result_count: u64,
    pub text: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventCompositionChildCall {
    #[serde(rename = "runId")]
    pub run_id: String,
    #[serde(rename = "toolCallId")]
    pub tool_call_id: String,
    #[serde(rename = "toolName")]
    pub tool_name: String,
    #[serde(rename = "operationIndex")]
    pub operation_index: u64,
    pub annotations: Value,
    #[serde(rename = "requestedSideEffectLevel")]
    pub requested_side_effect_level: String,
    #[serde(rename = "policyContext")]
    pub policy_context: Value,
    #[serde(rename = "rawInput")]
    pub raw_input: Value,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventCompositionChildResult {
    #[serde(rename = "runId")]
    pub run_id: String,
    #[serde(rename = "toolCallId")]
    pub tool_call_id: String,
    #[serde(rename = "toolName")]
    pub tool_name: String,
    #[serde(rename = "operationIndex")]
    pub operation_index: u64,
    pub status: String,
    #[serde(rename = "rawOutput")]
    pub raw_output: Value,
    pub error: Option<String>,
    #[serde(rename = "errorCategory")]
    pub error_category: Option<String>,
    pub executor: Value,
    #[serde(rename = "durationMs")]
    pub duration_ms: Option<u64>,
    #[serde(rename = "executionDurationMs")]
    pub execution_duration_ms: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventCompositionError {
    #[serde(rename = "runId")]
    pub run_id: String,
    pub language: String,
    #[serde(rename = "snippetHash")]
    pub snippet_hash: String,
    #[serde(rename = "bindingManifestHash")]
    pub binding_manifest_hash: String,
    #[serde(rename = "requestedSideEffectCeiling")]
    pub requested_side_effect_ceiling: String,
    pub stdout: Option<String>,
    pub stderr: Option<String>,
    pub artifacts: Vec<Value>,
    pub result: Value,
    #[serde(rename = "failureCategory")]
    pub failure_category: Option<String>,
    pub error: Option<String>,
    #[serde(rename = "durationMs")]
    pub duration_ms: Option<u64>,
    pub metadata: Value,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventCompositionFinish {
    #[serde(rename = "runId")]
    pub run_id: String,
    pub language: String,
    #[serde(rename = "snippetHash")]
    pub snippet_hash: String,
    #[serde(rename = "bindingManifestHash")]
    pub binding_manifest_hash: String,
    #[serde(rename = "requestedSideEffectCeiling")]
    pub requested_side_effect_ceiling: String,
    pub stdout: Option<String>,
    pub stderr: Option<String>,
    pub artifacts: Vec<Value>,
    pub result: Value,
    #[serde(rename = "failureCategory")]
    pub failure_category: Option<String>,
    pub error: Option<String>,
    #[serde(rename = "durationMs")]
    pub duration_ms: Option<u64>,
    pub metadata: Value,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventCompositionStart {
    #[serde(rename = "runId")]
    pub run_id: String,
    pub language: String,
    #[serde(rename = "snippetHash")]
    pub snippet_hash: String,
    #[serde(rename = "bindingManifestHash")]
    pub binding_manifest_hash: String,
    #[serde(rename = "requestedSideEffectCeiling")]
    pub requested_side_effect_ceiling: String,
    pub stdout: Option<String>,
    pub stderr: Option<String>,
    pub artifacts: Vec<Value>,
    pub result: Value,
    #[serde(rename = "failureCategory")]
    pub failure_category: Option<String>,
    pub error: Option<String>,
    #[serde(rename = "durationMs")]
    pub duration_ms: Option<u64>,
    pub metadata: Value,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventControlOutcome {
    #[serde(rename = "controlId")]
    pub control_id: String,
    pub method: String,
    pub outcome: String,
    pub status: String,
    pub actor: Value,
    pub target: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub metadata: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventDaemonWatchdogTripped {
    pub attempts: u64,
    #[serde(rename = "elapsedMs")]
    pub elapsed_ms: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventFeedbackInjected {
    #[serde(rename = "feedbackKind")]
    pub feedback_kind: String,
    pub content: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub delivered: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub iteration: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub streak: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "toolName")]
    pub tool_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "turnClaimedForRepair")]
    pub turn_claimed_for_repair: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventFinalWrapupUnconsumedToolCall {
    #[serde(rename = "parseStatus")]
    pub parse_status: String,
    #[serde(rename = "parsedCallCount")]
    pub parsed_call_count: u64,
    #[serde(rename = "toolNames")]
    pub tool_names: Vec<String>,
    pub diagnostics: Vec<String>,
    #[serde(rename = "evidenceLine")]
    pub evidence_line: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventFinalWrapup {
    #[serde(rename = "finalStatus")]
    pub final_status: String,
    #[serde(rename = "stopReason")]
    pub stop_reason: String,
    pub iteration: u64,
    #[serde(rename = "hostDirective")]
    pub host_directive: bool,
    #[serde(rename = "terminalKind")]
    pub terminal_kind: String,
    #[serde(rename = "unconsumedToolCall")]
    pub unconsumed_tool_call: Option<HarnAgentEventFinalWrapupUnconsumedToolCall>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventHostAttachment {
    #[serde(rename = "injectionId")]
    pub injection_id: String,
    #[serde(rename = "mediaType")]
    pub media_type: String,
    pub flavor: Value,
    #[serde(rename = "artifactPointer")]
    pub artifact_pointer: String,
    pub sha256: String,
    #[serde(rename = "sizeBytes")]
    pub size_bytes: u64,
    pub rendered: Value,
    pub description: Option<String>,
    #[serde(rename = "descriptionModel")]
    pub description_model: Option<String>,
    pub delivery: Value,
    #[serde(rename = "deliveredAtSeam")]
    pub delivered_at_seam: Option<String>,
    pub sequence: u64,
    pub provenance: Value,
    pub sanitization: Value,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventHostToolResult {
    #[serde(rename = "injectionId")]
    pub injection_id: String,
    #[serde(rename = "toolCallId")]
    pub tool_call_id: String,
    #[serde(rename = "toolName")]
    pub tool_name: String,
    #[serde(rename = "toolKind")]
    pub tool_kind: Value,
    #[serde(rename = "rawInput")]
    pub raw_input: Value,
    pub status: String,
    #[serde(rename = "rawOutput")]
    pub raw_output: Value,
    #[serde(rename = "resultPointer")]
    pub result_pointer: Option<String>,
    pub error: Option<String>,
    #[serde(rename = "durationMs")]
    pub duration_ms: Option<u64>,
    pub delivery: Value,
    #[serde(rename = "deliveredAtSeam")]
    pub delivered_at_seam: Option<String>,
    pub sequence: u64,
    pub provenance: Value,
    pub sanitization: Value,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventIterationEnd {
    pub iteration: u64,
    #[serde(rename = "iterationInfo")]
    pub iteration_info: Value,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventIterationStart {
    pub iteration: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventJudgeDecision {
    pub iteration: u64,
    pub verdict: String,
    pub reasoning: String,
    #[serde(rename = "nextStep")]
    pub next_step: Option<String>,
    #[serde(rename = "judgeDurationMs")]
    pub judge_duration_ms: u64,
    pub source: Option<String>,
    pub trigger: Option<String>,
    pub reason: Option<String>,
    pub confirm: Option<bool>,
    #[serde(rename = "convertedFrom")]
    pub converted_from: Option<String>,
    #[serde(rename = "escalationRecommended")]
    pub escalation_recommended: Option<bool>,
    #[serde(rename = "escalationTarget")]
    pub escalation_target: Option<String>,
    #[serde(rename = "judgeVerdict")]
    pub judge_verdict: Option<String>,
    #[serde(rename = "override")]
    pub override_value: Value,
    #[serde(rename = "gapClass")]
    pub gap_class: Option<String>,
    #[serde(rename = "judgeOutcome")]
    pub judge_outcome: Option<String>,
    #[serde(rename = "terminalEvidencePreserved")]
    pub terminal_evidence_preserved: Option<bool>,
    #[serde(rename = "requirementReport")]
    pub requirement_report: Value,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventJudgeStarted {
    pub iteration: u64,
    pub trigger: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventLoopCheckpoint {
    pub iteration: u64,
    #[serde(rename = "checkpointKind")]
    pub checkpoint_kind: String,
    pub delivered: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "dispatchSkipped")]
    pub dispatch_skipped: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "inboxDelivered")]
    pub inbox_delivered: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "typedDelivered")]
    pub typed_delivered: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventLoopControlDecision {
    pub iteration: u64,
    pub action: String,
    #[serde(rename = "oldLimit")]
    pub old_limit: u64,
    #[serde(rename = "newLimit")]
    pub new_limit: u64,
    pub reason: String,
    pub status: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventLoopStuck {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "lastIteration")]
    pub last_iteration: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "maxNudges")]
    pub max_nudges: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "tailExcerpt")]
    pub tail_excerpt: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventMcpAuthRequired {
    pub server: String,
    pub resource: String,
    pub scope: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventMcpCatalogChanged {
    pub server: Option<String>,
    pub reason: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventMcpNotification {
    pub server: String,
    pub method: String,
    pub direction: String,
    pub params: Value,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventMissingToolCallVerdict {
    pub iteration: u64,
    pub action: String,
    #[serde(rename = "originalAction")]
    pub original_action: String,
    #[serde(rename = "toolName")]
    pub tool_name: String,
    pub confidence: serde_json::Number,
    #[serde(rename = "confidenceThreshold")]
    pub confidence_threshold: serde_json::Number,
    pub evidence: String,
    pub language: Option<String>,
    #[serde(rename = "classifierKind")]
    pub classifier_kind: Option<String>,
    pub model: Option<String>,
    pub error: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventModelJob {
    pub event: Value,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventOrchestrationDecision {
    pub decision: Value,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventPackThinkingStripped {
    pub model: String,
    pub requested: String,
    pub reason: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventProgressReported {
    pub message: Option<String>,
    pub entries: Value,
    pub replace: bool,
    pub metadata: Value,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventProviderUsage {
    pub call_id: String,
    pub provider: String,
    pub model: String,
    pub run_usage: Value,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventPurposeLabel {
    pub label: String,
    pub source: String,
    pub iteration: Option<u64>,
    #[serde(rename = "toolCallIds")]
    pub tool_call_ids: Vec<String>,
    #[serde(rename = "toolCallCount")]
    pub tool_call_count: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventRepairOutputContractApplied {
    pub iteration: u64,
    #[serde(rename = "toolCount")]
    pub tool_count: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventRequireSuccessfulToolsViolation {
    #[serde(rename = "violationKind")]
    pub violation_kind: String,
    pub source: String,
    pub actor: Option<String>,
    #[serde(rename = "runId")]
    pub run_id: Option<String>,
    #[serde(rename = "redactedSummary")]
    pub redacted_summary: String,
    #[serde(rename = "recurrenceHints")]
    pub recurrence_hints: Vec<String>,
    pub metadata: Value,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventSelfConsistencyTie {
    pub answer: String,
    pub total: u64,
    pub distribution: Value,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventSessionClosed {
    pub reason: String,
    pub status: String,
    pub metadata: Value,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventStepJudgeDecision {
    pub iteration: u64,
    pub verdict: String,
    pub reasoning: String,
    pub critique: String,
    pub confidence: serde_json::Number,
    #[serde(rename = "judgeDurationMs")]
    pub judge_duration_ms: u64,
    pub vetoed: bool,
    pub skipped: bool,
    pub reason: Option<String>,
    #[serde(rename = "judgeError")]
    pub judge_error: bool,
    #[serde(rename = "unavailableReason")]
    pub unavailable_reason: Option<String>,
    #[serde(rename = "unavailableCount")]
    pub unavailable_count: u64,
    #[serde(rename = "onVeto")]
    pub on_veto: String,
    #[serde(rename = "inputTokens")]
    pub input_tokens: u64,
    #[serde(rename = "outputTokens")]
    pub output_tokens: u64,
    #[serde(rename = "costUsd")]
    pub cost_usd: serde_json::Number,
    pub provider: String,
    pub model: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventSubagentJoin {
    #[serde(rename = "parentSessionId")]
    pub parent_session_id: String,
    #[serde(rename = "parentRunId")]
    pub parent_run_id: String,
    #[serde(rename = "childSessionId")]
    pub child_session_id: String,
    #[serde(rename = "childRunId")]
    pub child_run_id: String,
    #[serde(rename = "workerId")]
    pub worker_id: String,
    #[serde(rename = "completedAtMs")]
    pub completed_at_ms: i64,
    #[serde(rename = "joinedAtMs")]
    pub joined_at_ms: i64,
    #[serde(rename = "collectionLagMs")]
    pub collection_lag_ms: i64,
    #[serde(rename = "waitStartedAtMs")]
    pub wait_started_at_ms: Option<i64>,
    #[serde(rename = "waitMs")]
    pub wait_ms: Option<u64>,
    #[serde(rename = "resultProcessingStartedAtMs")]
    pub result_processing_started_at_ms: Option<i64>,
    #[serde(rename = "resultProcessingCompletedAtMs")]
    pub result_processing_completed_at_ms: Option<i64>,
    #[serde(rename = "resultProcessingMs")]
    pub result_processing_ms: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventSubagentStop {
    #[serde(rename = "parentRunId")]
    pub parent_run_id: String,
    #[serde(rename = "childRunId")]
    pub child_run_id: String,
    #[serde(rename = "parentSessionId")]
    pub parent_session_id: Option<String>,
    #[serde(rename = "childSessionId")]
    pub child_session_id: Option<String>,
    #[serde(rename = "terminalStatus")]
    pub terminal_status: String,
    #[serde(rename = "terminalClass")]
    pub terminal_class: String,
    pub reason: String,
    #[serde(rename = "resultRef")]
    pub result_ref: Option<String>,
    #[serde(rename = "receiptRef")]
    pub receipt_ref: Option<String>,
    pub cancellation: Value,
    pub timeout: Value,
    #[serde(rename = "completedAtMs")]
    pub completed_at_ms: i64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventToolBatchDisposition {
    pub receipt: Value,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventToolBatchProposalResolutionEventResolution {
    pub proposal_id: String,
    pub source_batch_id: String,
    pub source_tool_call_id: String,
    pub tool_name: String,
    pub resolution: String,
    pub reason: String,
    pub confirmation_call_id: Option<String>,
    pub pending_count: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventToolBatchProposalResolutionEvent {
    pub resolution: HarnAgentEventToolBatchProposalResolutionEventResolution,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventToolCallAudit {
    #[serde(rename = "toolCallId")]
    pub tool_call_id: String,
    #[serde(rename = "toolName")]
    pub tool_name: String,
    pub audit: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub receipt: Option<Value>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventToolFormatOverride {
    pub provider: String,
    pub model: String,
    #[serde(rename = "requestedFormat")]
    pub requested_format: String,
    #[serde(rename = "recommendedFormat")]
    pub recommended_format: String,
    #[serde(rename = "catalogParity")]
    pub catalog_parity: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "appliedFormat")]
    pub applied_format: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "overrideReason")]
    pub override_reason: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub steered: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventTurnPhaseChanged {
    pub phase: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub candidate_reply: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub outcome: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventTypedCheckpoint {
    pub checkpoint: Value,
}
