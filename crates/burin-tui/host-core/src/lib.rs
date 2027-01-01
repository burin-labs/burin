//! Shared product policy over Harn-owned catalog facts and measured host facts.
//! No process environment, network, filesystem, VM, or native UI dependencies.

use harn_provider_catalog::{
    AutomaticModelEligibilityDecision, AutomaticModelEligibilitySchema, CatalogModel,
    CatalogVariant, DeprecationStatus, ModelEligibilityMeasurementKind, ProviderCatalogArtifact,
    ProviderClassification,
};
use std::collections::{BTreeMap, BTreeSet};

pub mod first_run;
pub mod inference_speed;
pub mod message_receipt;
pub mod metadata_line;
pub mod route_readiness;

/// What the model reads when the person closes a question or stops the turn.
pub const QUESTION_NO_ANSWER: &str = "The person closed the question without an answer. This is not permission. Do not do anything that needed a yes. Continue only with work that does not depend on the answer, or stop and say what you need to know.";

// Identity is projected mechanically from Harn's generated owning schema.
include!(concat!(env!("OUT_DIR"), "/catalog_identity.rs"));

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DefaultModelSupply {
    /// An installed local model, preferring the catalog's recommended one.
    Local,
    /// The catalog's measured automatic default, whatever is installed.
    Catalog,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ProviderInventory {
    Unknown,
    Measured { model_ids: Vec<String> },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProviderInventoryEntry {
    pub provider: String,
    pub inventory: ProviderInventory,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ModelRoute {
    pub provider: String,
    pub model_id: String,
    pub alias: Option<String>,
    pub tool_format: Option<String>,
    pub context_window: Option<u64>,
    pub runtime_context_window: Option<u64>,
    pub logical_model: Option<String>,
    pub route_substituted_from: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HostCoreError {
    InvalidCatalog,
    InvalidInventory,
}

impl std::fmt::Display for HostCoreError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::InvalidCatalog => "Invalid provider catalog",
            Self::InvalidInventory => "Invalid provider inventory",
        })
    }
}
impl std::error::Error for HostCoreError {}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ModelMembership {
    Unknown,
    Installed,
    Absent,
}

#[derive(Clone, Debug)]
pub struct HostCoreCatalog {
    catalog: ProviderCatalogArtifact,
}

impl HostCoreCatalog {
    /// See [`first_run::hosted_credential_sets`].
    pub fn hosted_credential_sets(&self) -> Vec<first_run::HostedCredentialSet> {
        first_run::hosted_credential_sets(&self.catalog.providers)
    }

    pub fn new(catalog_json: String) -> Result<Self, HostCoreError> {
        let value: serde_json::Value =
            serde_json::from_str(&catalog_json).map_err(|_| HostCoreError::InvalidCatalog)?;
        if !value.is_object() {
            return Err(HostCoreError::InvalidCatalog);
        }
        let catalog: ProviderCatalogArtifact =
            serde_json::from_value(value).map_err(|_| HostCoreError::InvalidCatalog)?;
        if catalog.schema_version != CATALOG_SCHEMA_VERSION || catalog.schema != CATALOG_SCHEMA_ID {
            return Err(HostCoreError::InvalidCatalog);
        }
        Ok(Self { catalog })
    }

    /// Trusted typed Rust consumers share the already-parsed owning artifact.
    pub fn from_catalog(catalog: ProviderCatalogArtifact) -> Self {
        Self { catalog }
    }

    pub fn select_default_model(
        &self,
        supply: DefaultModelSupply,
        inventory: Vec<ProviderInventoryEntry>,
    ) -> Result<Option<ModelRoute>, HostCoreError> {
        let inventory = Inventory::new(inventory)?;
        if supply == DefaultModelSupply::Catalog {
            if let Some(variant) = automatic_variant(&self.catalog) {
                if let Some(route) = self.default_variant(&variant.id) {
                    return Ok(Some(route));
                }
            }
        }
        let preferred = self.recommended_local_model();
        // Catalog supply selects the measured catalog default. Local runtime
        // inventory only constrains the local-supply branch.
        if supply == DefaultModelSupply::Catalog {
            return Ok(preferred);
        }
        if let Some(route) = &preferred {
            if inventory.contains(&route.provider, &route.model_id) == ModelMembership::Installed {
                return Ok(preferred);
            }
        }
        Ok(self
            .local_providers()
            .find_map(|provider| self.installed(provider, &inventory))
            .or(preferred))
    }

    /// The catalog's recommended local model, whatever is installed: the
    /// `local` variant, else the first local provider's default. Selection
    /// prefers it when installed; a surface names it as the one to pull when
    /// selection had to settle for another installed model.
    pub fn recommended_local_model(&self) -> Option<ModelRoute> {
        self.default_variant("local").or_else(|| {
            self.local_providers()
                .find_map(|provider| self.default_model_for_provider(provider))
        })
    }

    pub fn installed_default_model(
        &self,
        provider: String,
        inventory: Vec<ProviderInventoryEntry>,
    ) -> Result<Option<ModelRoute>, HostCoreError> {
        let inventory = Inventory::new(inventory)?;
        Ok(self.installed(&provider.trim().to_ascii_lowercase(), &inventory))
    }

    pub fn contains(
        &self,
        provider: String,
        model_id: String,
        inventory: Vec<ProviderInventoryEntry>,
    ) -> Result<ModelMembership, HostCoreError> {
        Ok(Inventory::new(inventory)?.contains(&provider, &model_id))
    }

    fn local_providers(&self) -> impl Iterator<Item = &str> {
        self.catalog
            .providers
            .iter()
            .filter(|provider| matches!(provider.classification, ProviderClassification::Local))
            .map(|provider| provider.id.as_str())
    }

    fn model(&self, provider: &str, model_id: &str) -> Option<&CatalogModel> {
        self.catalog
            .models
            .iter()
            .find(|model| model.provider == provider && model.id == model_id)
            .or_else(|| {
                self.catalog.models.iter().find(|model| {
                    model.provider == provider && model.wire_model.as_deref() == Some(model_id)
                })
            })
            .filter(|model| model.deprecation.status != DeprecationStatus::Deprecated)
    }

    pub fn default_model_for_provider(&self, provider: &str) -> Option<ModelRoute> {
        self.model(provider, self.catalog.qc_defaults.get(provider)?)
            .map(|model| route(model, None))
    }

    pub fn default_variant(&self, id: &str) -> Option<ModelRoute> {
        let variant = self
            .catalog
            .variants
            .iter()
            .find(|variant| variant.id == id)?;
        self.model(&variant.provider, &variant.model_id)
            .map(|model| route(model, Some(variant.id.clone())))
    }

    fn installed(&self, provider: &str, inventory: &Inventory) -> Option<ModelRoute> {
        self.default_model_for_provider(provider)
            .filter(|model| {
                inventory.contains(provider, &model.model_id) == ModelMembership::Installed
            })
            .or_else(|| {
                self.catalog
                    .models
                    .iter()
                    .find(|model| {
                        model.provider == provider
                            && model.deprecation.status != DeprecationStatus::Deprecated
                            && inventory.contains(provider, &model.id) == ModelMembership::Installed
                    })
                    .map(|model| route(model, None))
            })
    }
}

/// Exactly one measured eligible variant may supply the automatic default.
pub fn automatic_variant(catalog: &ProviderCatalogArtifact) -> Option<&CatalogVariant> {
    let mut eligible = catalog
        .variants
        .iter()
        .filter(|variant| is_automatic_eligible(variant));
    let only = eligible.next()?;
    eligible.next().is_none().then_some(only)
}

/// Measured automatic eligibility is shared by selection and picker projection.
pub fn is_automatic_eligible(variant: &CatalogVariant) -> bool {
    variant
        .automatic_eligibility
        .as_ref()
        .is_some_and(|eligibility| {
            eligibility.schema == AutomaticModelEligibilitySchema::V1
                && eligibility.decision == AutomaticModelEligibilityDecision::Eligible
                && !eligibility.receipts.is_empty()
                && eligibility.receipts.iter().any(|receipt| {
                    receipt.kind == ModelEligibilityMeasurementKind::ToolCallFidelity
                })
                && eligibility
                    .receipts
                    .iter()
                    .any(|receipt| receipt.kind == ModelEligibilityMeasurementKind::ProviderHealth)
                && eligibility.receipts.iter().all(|receipt| {
                    receipt.trials > 0
                        && receipt.passed <= receipt.trials
                        && !receipt.source.trim().is_empty()
                        && !receipt.observed_at.trim().is_empty()
                        && !receipt.harn_version.trim().is_empty()
                })
        })
}

fn route(model: &CatalogModel, alias: Option<String>) -> ModelRoute {
    let support = &model.tool_support;
    ModelRoute {
        provider: model.provider.clone(),
        model_id: model.id.clone(),
        alias,
        tool_format: support
            .preferred_format
            .as_deref()
            .map(str::trim)
            .filter(|format| !format.is_empty())
            .map(str::to_owned)
            .or_else(|| support.native.then(|| "native".to_owned()))
            .or_else(|| support.text.then(|| "json".to_owned())),
        context_window: Some(model.context_window),
        runtime_context_window: model.runtime_context_window,
        logical_model: model.logical_model.clone(),
        route_substituted_from: None,
    }
}

/// Normalize once per request; unknown is not an empty successful measurement.
struct Inventory(BTreeMap<String, Option<BTreeSet<String>>>);
impl Inventory {
    fn new(entries: Vec<ProviderInventoryEntry>) -> Result<Self, HostCoreError> {
        let mut inventory = BTreeMap::new();
        for entry in entries {
            let provider = entry.provider.trim().to_ascii_lowercase();
            if provider.is_empty() {
                return Err(HostCoreError::InvalidInventory);
            }
            let models = match entry.inventory {
                ProviderInventory::Unknown => None,
                ProviderInventory::Measured { model_ids } => {
                    if model_ids.iter().any(|id| id.trim().is_empty()) {
                        return Err(HostCoreError::InvalidInventory);
                    }
                    Some(
                        model_ids
                            .iter()
                            .map(|id| normalize_model(&provider, id).to_owned())
                            .collect(),
                    )
                }
            };
            if inventory
                .get(&provider)
                .is_some_and(|existing| existing != &models)
            {
                return Err(HostCoreError::InvalidInventory);
            }
            inventory.insert(provider, models);
        }
        Ok(Self(inventory))
    }
    fn contains(&self, provider: &str, model_id: &str) -> ModelMembership {
        let provider = provider.trim().to_ascii_lowercase();
        match self.0.get(&provider).and_then(Option::as_ref) {
            None => ModelMembership::Unknown,
            Some(models) if models.contains(normalize_model(&provider, model_id)) => {
                ModelMembership::Installed
            }
            Some(_) => ModelMembership::Absent,
        }
    }
}
fn normalize_model<'a>(provider: &str, model: &'a str) -> &'a str {
    let model = model.trim();
    if provider == "ollama" {
        model.strip_suffix(":latest").unwrap_or(model)
    } else {
        model
    }
}
