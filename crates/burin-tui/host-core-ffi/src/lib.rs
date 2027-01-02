//! Synchronous native projections of shared host contracts.

use std::sync::Arc;

/// The version this library was built as, and so the app's that links it.
#[uniffi::export]
pub fn burin_version() -> String {
    burin_tui_util::product_info::version().to_string()
}

#[uniffi::export]
pub fn prepare_default_harn_state_directory(project_root: String) -> String {
    burin_tui_util::paths::prepare_harn_state_dir_with_override(project_root, None)
        .to_string_lossy()
        .into_owned()
}

#[uniffi::export]
pub fn question_no_answer() -> String {
    burin_host_core::QUESTION_NO_ANSWER.into()
}

pub use burin_tui_permissions::ApprovalRuleAuthority;

#[uniffi::remote(Record)]
struct ApprovalRuleAuthority {
    source: String,
    literal_identity: bool,
}

#[uniffi::export]
pub fn approval_rule_authority(source: Option<String>) -> ApprovalRuleAuthority {
    burin_tui_permissions::approval_rule_authority(source)
}

mod feature_flags;
mod message_receipt;
mod monitor;
mod permission;
mod policy_store;
mod session_inputs;
mod skills;
mod workspace_trust;
pub use burin_tui_util::privacy_profile::PrivacyProfile;
pub use permission::PermissionError;
pub use policy_store::*;
pub use workspace_trust::*;

#[uniffi::remote(Error)]
enum PermissionError {
    InvalidPolicy { reason: String },
    InvalidRequest { reason: String },
    InvalidDecision { reason: String },
}

#[uniffi::export]
pub fn evaluate_approval_policy(
    policy_json: String,
    request_json: String,
) -> Result<String, PermissionError> {
    permission::evaluate_approval_policy(policy_json, request_json)
}

#[uniffi::export]
pub fn capture_approval_decision(
    request_json: String,
    allow: bool,
) -> Result<String, PermissionError> {
    permission::capture_approval_decision(request_json, allow)
}

pub use burin_host_core::first_run::{
    FirstRunAnswer, FirstRunCard, FirstRunFacts, FirstRunOption, HostedCredentialSet,
    InferenceReach,
};

#[uniffi::remote(Record)]
struct HostedCredentialSet {
    provider: String,
    names: Vec<String>,
}

#[uniffi::remote(Enum)]
enum InferenceReach {
    LocalOnly,
    HostedOpenWeight,
    AnyHosted,
}

#[uniffi::remote(Record)]
struct PrivacyProfile {
    inference_reach: InferenceReach,
    allow_training_discounts: bool,
}

#[uniffi::export]
pub fn privacy_tightened(saved: PrivacyProfile, launched: PrivacyProfile) -> bool {
    saved.is_tighter_than(&launched)
}

#[uniffi::remote(Record)]
struct FirstRunFacts {
    trust_pending: bool,
    hosted_credential: bool,
    destination_saved: bool,
}

#[uniffi::remote(Record)]
struct FirstRunOption {
    id: String,
    label: String,
    trust: bool,
    destination: Option<InferenceReach>,
}

#[uniffi::remote(Record)]
struct FirstRunCard {
    title: String,
    question: String,
    detail: String,
    options: Vec<FirstRunOption>,
    default_index: u32,
}

#[uniffi::remote(Record)]
struct FirstRunAnswer {
    trust: bool,
    destination: Option<InferenceReach>,
}

/// The first-run card both hosts show, or none when nothing is pending.
#[uniffi::export]
pub fn first_run_card(facts: FirstRunFacts) -> Option<FirstRunCard> {
    burin_host_core::first_run::first_run_card(facts)
}

/// What a first-run option id answers.
#[uniffi::export]
pub fn first_run_answer(option_id: String) -> FirstRunAnswer {
    burin_host_core::first_run::first_run_answer(&option_id)
}

#[uniffi::export]
pub fn suggested_model_disclosure(provider: String) -> String {
    burin_host_core::first_run::suggested_model_disclosure(&provider)
}

#[uniffi::export]
pub fn automatic_routing_disclosure() -> String {
    burin_host_core::first_run::AUTOMATIC_ROUTING_DISCLOSURE.to_string()
}

#[uniffi::export]
pub fn added_hosted_provider_notice(names: Vec<String>) -> String {
    burin_host_core::first_run::added_hosted_provider_notice(&names)
}

#[uniffi::export]
pub fn undisclosed_hosted_providers(
    disclosed: Option<Vec<String>>,
    configured: Vec<String>,
) -> Vec<String> {
    burin_host_core::first_run::undisclosed_hosted_providers(disclosed.as_deref(), &configured)
}

pub use burin_host_core::inference_speed::{InferenceSpeedFacts, InferenceSpeedLabel};

#[uniffi::remote(Record)]
struct InferenceSpeedFacts {
    phase: String,
    is_final: bool,
    time_to_first_token_ms: Option<u64>,
    output_tokens: u64,
    output_tokens_per_second: Option<f64>,
    token_source: String,
}

#[uniffi::remote(Record)]
struct InferenceSpeedLabel {
    full: String,
    compact: String,
    detail: String,
}

/// The speed chip both hosts show for one measurement, or none without a rate.
#[uniffi::export]
pub fn inference_speed_label(facts: InferenceSpeedFacts) -> Option<InferenceSpeedLabel> {
    burin_host_core::inference_speed::inference_speed_label(&facts)
}

pub use burin_host_core::route_readiness::{
    RouteFacts, RouteProbe, RouteReadiness, RouteReadinessState,
};
pub use burin_host_core::{
    DefaultModelSupply, HostCoreError, ModelMembership, ModelRoute, ProviderInventory,
    ProviderInventoryEntry,
};

uniffi::setup_scaffolding!();

// Remote derives use the pure types directly. Their field constructors and
// exhaustive enum matches make changes to the pure contract a compile failure
// until the foreign projection is updated.
#[uniffi::remote(Enum)]
enum DefaultModelSupply {
    Local,
    Catalog,
}

#[uniffi::remote(Enum)]
enum ProviderInventory {
    Unknown,
    Measured { model_ids: Vec<String> },
}

#[uniffi::remote(Record)]
struct ProviderInventoryEntry {
    provider: String,
    inventory: ProviderInventory,
}

#[uniffi::remote(Record)]
struct ModelRoute {
    provider: String,
    model_id: String,
    alias: Option<String>,
    tool_format: Option<String>,
    context_window: Option<u64>,
    runtime_context_window: Option<u64>,
    logical_model: Option<String>,
    route_substituted_from: Option<String>,
}

#[uniffi::remote(Error)]
enum HostCoreError {
    InvalidCatalog,
    InvalidInventory,
}

#[uniffi::remote(Enum)]
enum ModelMembership {
    Unknown,
    Installed,
    Absent,
}

#[uniffi::remote(Enum)]
enum RouteProbe {
    Unknown,
    Available,
    Unavailable,
}

#[uniffi::remote(Record)]
struct RouteFacts {
    provider: String,
    model_id: String,
    automatic: bool,
    local_probe: RouteProbe,
    keyed_providers: Vec<String>,
}

#[uniffi::remote(Enum)]
enum RouteReadinessState {
    Ready,
    Unknown,
    Unavailable,
}

#[uniffi::remote(Record)]
struct RouteReadiness {
    state: RouteReadinessState,
    suggestion: Option<ModelRoute>,
}

#[derive(uniffi::Object)]
pub struct HostCoreCatalog {
    inner: burin_host_core::HostCoreCatalog,
}

#[uniffi::export]
impl HostCoreCatalog {
    #[uniffi::constructor]
    pub fn new(catalog_json: String) -> Result<Arc<Self>, HostCoreError> {
        Ok(Arc::new(Self {
            inner: burin_host_core::HostCoreCatalog::new(catalog_json)?,
        }))
    }

    pub fn select_default_model(
        &self,
        supply: DefaultModelSupply,
        inventory: Vec<ProviderInventoryEntry>,
    ) -> Result<Option<ModelRoute>, HostCoreError> {
        self.inner.select_default_model(supply, inventory)
    }

    /// Hosted providers and every credential name that unlocks each.
    pub fn hosted_credential_sets(&self) -> Vec<HostedCredentialSet> {
        self.inner.hosted_credential_sets()
    }

    pub fn recommended_local_model(&self) -> Option<ModelRoute> {
        self.inner.recommended_local_model()
    }

    pub fn route_readiness(&self, facts: RouteFacts) -> RouteReadiness {
        self.inner.route_readiness(facts)
    }

    /// The catalog's own default for one provider, never catalog order.
    pub fn provider_default_model(&self, provider: String) -> Option<ModelRoute> {
        self.inner
            .default_model_for_provider(&provider.trim().to_ascii_lowercase())
    }

    pub fn installed_default_model(
        &self,
        provider: String,
        inventory: Vec<ProviderInventoryEntry>,
    ) -> Result<Option<ModelRoute>, HostCoreError> {
        self.inner.installed_default_model(provider, inventory)
    }

    pub fn contains(
        &self,
        provider: String,
        model_id: String,
        inventory: Vec<ProviderInventoryEntry>,
    ) -> Result<ModelMembership, HostCoreError> {
        self.inner.contains(provider, model_id, inventory)
    }
}
