//! Harn provider-catalog helpers shared by the Rust TUI and headless runner.
//!
//! Harn owns the catalog schema and Burin vendors the generated JSON artifact
//! while runtime catalog fetching rolls out. This module keeps Burin's Rust
//! surfaces on that single artifact: picker rows, `--model` resolution, API-key
//! preflight, and Harn session model pins all flow through the same parser.

use std::collections::{BTreeMap, HashSet};
use std::fmt;
use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::model_selection_config::{MODEL_ENV, PROVIDER_ENV};
use crate::paths::resolve_provider_catalog_path;
use crate::provider_env;

mod local_inventory;
mod picker;

pub use local_inventory::LocalModelInventory;

/// Variant id Harn's generated catalog uses for the preferred local/offline
/// route. This remains the fallback for catalogs that do not define the hosted
/// balanced variant.
pub const DEFAULT_LOCAL_VARIANT: &str = "local";

/// The provider for deliberate raw local/provider-qualified ids not in the
/// catalog. This preserves local Ollama tag usage without masking bare typos.
pub const DEFAULT_PASSTHROUGH_PROVIDER: &str = "ollama";

/// A resolved provider/model pair to feed Harn.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ResolvedModel {
    /// The `HARN_LLM_PROVIDER` value.
    pub provider: String,
    /// The provider-native model id.
    pub model_id: String,
    /// Harn tool-call format selected by the provider catalog, when known.
    pub tool_format: Option<String>,
    /// Catalog context window advertised by the provider, when known.
    pub context_window: Option<u64>,
    /// Runtime cap Burin should actually plan against, when lower than the
    /// provider-advertised window.
    pub runtime_context_window: Option<u64>,
    /// Shared logical identity of the model this route serves, when the catalog
    /// declares one. Two rows with the same `logical_model` are the same model
    /// reached over different provider routes.
    pub logical_model: Option<String>,
    /// The `provider:model_id` route the selector originally named, when this
    /// resolution was re-routed to a credentialed row serving the same
    /// `logical_model`. `None` means the named route was used as written.
    pub route_substituted_from: Option<String>,
}

impl From<burin_host_core::ModelRoute> for ResolvedModel {
    fn from(route: burin_host_core::ModelRoute) -> Self {
        Self {
            provider: route.provider,
            model_id: route.model_id,
            tool_format: route.tool_format,
            context_window: route.context_window,
            runtime_context_window: route.runtime_context_window,
            logical_model: route.logical_model,
            route_substituted_from: route.route_substituted_from,
        }
    }
}

impl ResolvedModel {
    /// Selector form accepted by Harn's `session/set_config_option(model)`.
    pub fn harn_selector(&self) -> String {
        format!("{}:{}", self.provider, self.model_id)
    }

    /// Effective context window to thread into Harn loop policy, when the
    /// selected route declares one.
    pub fn effective_context_window(&self) -> Option<i64> {
        self.runtime_context_window
            .or(self.context_window)
            .map(|value| value.min(i64::MAX as u64) as i64)
    }
}

/// Host-observed supply facts for availability-grouped picker projection.
///
/// Catalog identity stays in Harn; the host injects whether a direct credential
/// is currently usable so the picker can facet routes without inventing a
/// second provider table.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PickerHostReadiness {
    /// Provider ids that already have a usable direct credential or local
    /// runtime (auth not required, or required env present).
    pub configured_providers: HashSet<String>,
}

impl PickerHostReadiness {
    /// Derive readiness against catalog auth metadata, over the same credential
    /// precedence order preflight uses.
    ///
    /// The picker's "direct key" badge and preflight answer the same question,
    /// so they resolve it the same way: a key held only in the durable store
    /// marks the provider configured here too, instead of the picker showing
    /// unavailable for a credential the run would go on to accept.
    pub fn resolve(
        project_root: &str,
        catalog: &ProviderCatalog,
        durable: Option<&dyn provider_env::DurableCredentialSource>,
    ) -> Self {
        let mut configured_providers = HashSet::new();
        for provider in &catalog.providers {
            if provider_has_direct_supply(project_root, provider, durable) {
                configured_providers.insert(provider.id.clone());
            }
        }
        Self {
            configured_providers,
        }
    }
}

/// Availability/source facet for picker grouping. Order is presentation order.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum ModelPickerAvailability {
    /// Hosted route with a configured direct provider credential.
    ConfiguredHosted,
    /// Local/runtime route that is ready.
    LocalInstalled,
    /// Discoverable but missing a credential or local runtime.
    Unavailable,
}

impl ModelPickerAvailability {
    pub fn header_label(self) -> &'static str {
        match self {
            Self::ConfiguredHosted => "Configured hosted providers",
            Self::LocalInstalled => "Local installed",
            Self::Unavailable => "Unavailable",
        }
    }

    pub fn badge_label(self) -> &'static str {
        match self {
            Self::ConfiguredHosted => "direct key",
            Self::LocalInstalled => "local",
            Self::Unavailable => "unavailable",
        }
    }
}

/// One catalog-derived model-picker row.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ModelPickerEntry {
    /// Stable handle. For a concrete model this is its first alias name.
    pub selector: String,
    /// Every alias name of a concrete model; empty for a preset.
    pub aliases: Vec<String>,
    /// Primary row text.
    pub label: String,
    /// Secondary row text with provider/model/catalog facts.
    pub detail: String,
    /// Short supply/availability badge shown beside the label.
    pub badge: String,
    /// Provider id this row belongs to (used to group concrete models under a
    /// provider header).
    pub provider_id: String,
    /// Human-facing provider name (display name, falling back to the id).
    pub provider_display: String,
    /// `true` for a catalog variant (a "preset" such as Balanced), `false` for
    /// a concrete provider/model alias. Presets group above the providers.
    pub is_preset: bool,
    /// Availability/source facet for grouped browse order.
    pub availability: ModelPickerAvailability,
    /// Why an unavailable row cannot be used yet, when known.
    pub unavailable_reason: Option<String>,
    /// Match-only corpus: ids, aliases, capabilities, and synonyms.
    pub keywords: String,
    /// Catalog logical model identity, when distinct from the served route.
    pub logical_model: Option<String>,
    /// Effective served route (`provider:model_id`) for inspection.
    pub served_route: String,
    /// Compact reasoning-effort summary, when the model advertises levels.
    pub reasoning_label: Option<String>,
}

/// A catalog family coordinate resolved to Harn's typed model policy.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ModelFamilySelection {
    pub provider: String,
    pub model_id: String,
    pub reasoning_effort: Option<String>,
}

/// One generic one- or two-dimensional family cell.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ModelFamilyCell {
    pub coordinates: BTreeMap<String, String>,
    pub selection: Option<ModelFamilySelection>,
}

/// A catalog-authored landing preset with its resolved model policy.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedModelFamilyPreset {
    pub family_id: String,
    pub family_label: String,
    pub id: String,
    pub label: String,
    pub plain_blurb: String,
    pub coordinates: BTreeMap<String, String>,
    pub selection: ModelFamilySelection,
}

impl ModelFamilyCell {
    pub fn is_enabled(&self) -> bool {
        self.selection.is_some()
    }
}

/// Why a provider catalog could not be turned into a [`ProviderCatalog`].
///
/// Separate from [`ResolveError`] because it is a fact about the file rather
/// than about the caller's request; the resolver maps it to the arm that says
/// so.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CatalogLoadError {
    /// No catalog file could be read at the resolved path.
    Missing,
    /// A catalog file was read and could not be deserialized.
    Unreadable { path: String, detail: String },
}

/// A fatal, actionable model-resolution failure.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ResolveError {
    /// The caller omitted a model, but the generated provider catalog was not
    /// available to supply the default model.
    CatalogUnavailable { project_root: String },
    /// The provider catalog was found and could not be deserialized.
    ///
    /// Distinct from [`Self::CatalogUnavailable`], which means no catalog file
    /// was there at all. This one is schema drift, and it is never the caller's
    /// model that is wrong, so it must not be reported as an unknown alias.
    CatalogUnreadable { path: String, detail: String },
    /// The caller omitted a model, but the catalog has no usable default.
    MissingDefaultModel,
    /// No verified hosted default or confirmed installed local model is available.
    NoAutomaticModelReady,
    /// A bare token was not found in the catalog.
    UnknownAlias { requested: String },
    /// A provider-qualified selector (`provider/model`, `provider:model`, or a
    /// slash-namespaced id) did not resolve to any catalog route and is not a
    /// deliberate local tag.
    ///
    /// This is the fail-closed replacement for silently routing an
    /// unrecognised qualified selector to the local passthrough provider.
    UnresolvedSelector {
        requested: String,
        /// The provider-position segment, when the selector had one. Reported
        /// so the message can say which half of the selector is unknown.
        leading_segment: Option<String>,
    },
    /// A `prefix:model` selector whose prefix is a near miss for a hosted
    /// catalog provider and that no local runtime lists, such as
    /// `antropic:claude-…`. It would otherwise reach Ollama as a model tag.
    UnknownProvider {
        requested: String,
        provider: String,
        suggestion: String,
    },
    /// A hosted provider requires an API key and none of its env vars are set.
    MissingApiKey {
        provider: String,
        env_vars: Vec<String>,
    },
    /// The request resolved to a catalog row the catalog marks retired.
    ///
    /// Retired rows stay in the catalog so historical run records, eval ledger
    /// entries, and replays keep resolving the model identity they were
    /// recorded under. They are refused only for *new* selections, and only
    /// here, at config time — never at dispatch.
    RetiredModel {
        requested: String,
        model_id: String,
        note: Option<String>,
        superseded_by: Option<String>,
    },
}

/// The user-scope `.env` path to name when a key is missing.
///
/// Worth spelling out rather than saying "set an environment variable": a
/// session with no project has no project `.env` to edit, and pointing that
/// user at `BURIN_EVAL_ENV_FILE` names an eval surface at someone trying to
/// start an assistant (#6255).
fn user_dotenv_display() -> String {
    crate::paths::config_dir()
        .map(|dir| dir.join(".env").display().to_string())
        .unwrap_or_else(|| "~/.burin/.env".to_string())
}

impl ResolveError {
    /// Stable machine reason for verdict sidecars and structured logs.
    ///
    /// Preflight failures must land in the eval verdict sidecar as a typed
    /// `abort_category`, not only as prose in a run log, so this string is a
    /// contract: keep it stable and add a new arm rather than renaming one.
    pub fn code(&self) -> &'static str {
        match self {
            ResolveError::CatalogUnavailable { .. } => "model_catalog_unavailable",
            ResolveError::CatalogUnreadable { .. } => "model_catalog_unreadable",
            ResolveError::MissingDefaultModel => "model_default_missing",
            ResolveError::NoAutomaticModelReady => "model_automatic_unavailable",
            ResolveError::UnknownAlias { .. } => "model_selector_unresolved",
            ResolveError::UnresolvedSelector { .. } => "model_selector_unresolved",
            ResolveError::UnknownProvider { .. } => "model_provider_unknown",
            ResolveError::MissingApiKey { .. } => "model_provider_credential_missing",
            ResolveError::RetiredModel { .. } => "model_retired",
        }
    }
}

impl fmt::Display for ResolveError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ResolveError::CatalogUnavailable { project_root } => write!(
                f,
                "provider catalog not found for project root '{project_root}' or next to this \
                 burin binary, so no model can be resolved. Reinstall Burin, or set \
                 BURIN_PROVIDER_CATALOG to the bundled provider-catalog.json.",
            ),
            ResolveError::CatalogUnreadable { path, detail } => write!(
                f,
                "provider catalog at '{path}' could not be read: {detail}. The catalog was found; \
                 its contents do not match the expected schema, so no model could be resolved \
                 from it. Regenerate it, or point BURIN_PROVIDER_CATALOG at a current one.",
            ),
            ResolveError::MissingDefaultModel => write!(
                f,
                "provider catalog does not declare a usable default model variant or qc_default.",
            ),
            ResolveError::NoAutomaticModelReady => write!(
                f,
                "No automatic model is ready. Choose a model with --model, or start a local model \
                 server and install a model.",
            ),
            ResolveError::UnknownAlias { requested } => write!(
                f,
                "unknown model alias '{requested}'. It is not in the provider catalog and is not \
                 a provider-qualified id such as 'provider:model', provider-native id such as \
                 'vendor/model', or local tag such as 'model:tag'.",
            ),
            ResolveError::UnresolvedSelector {
                requested,
                leading_segment,
            } => {
                let leading = leading_segment.as_deref().unwrap_or("");
                write!(
                    f,
                    "model selector '{requested}' does not resolve to any provider route",
                )?;
                if !leading.is_empty() {
                    write!(f, "; '{leading}' is not a known provider")?;
                }
                write!(
                    f,
                    ". Use 'provider/model' or 'provider:model' with a provider from the \
                     catalog, a catalog alias, or a local tag such as 'model:tag'.",
                )
            }
            ResolveError::UnknownProvider {
                requested,
                provider,
                suggestion,
            } => write!(
                f,
                "unknown provider '{provider}'. Did you mean '{suggestion}'? '{requested}' names \
                 no catalog provider and no installed local model.",
            ),
            ResolveError::MissingApiKey { provider, env_vars } => {
                let joined = env_vars.join(" or ");
                write!(
                    f,
                    "provider '{provider}' requires an API key but none is set. Set {joined} in \
                     the environment, or put it in a '.env' file — beside your project, or at \
                     '{user_env}' for sessions that have no project. Or choose a local \
                     provider/model.",
                    user_env = user_dotenv_display(),
                )
            }
            ResolveError::RetiredModel {
                requested,
                model_id,
                note,
                superseded_by,
            } => {
                let via = if requested == model_id {
                    String::new()
                } else {
                    format!(" (resolved from '{requested}')")
                };
                write!(
                    f,
                    "model '{model_id}'{via} is retired and cannot be selected for new runs."
                )?;
                if let Some(superseded_by) = superseded_by {
                    write!(f, " Use '{superseded_by}' instead.")?;
                }
                if let Some(note) = note {
                    write!(f, " {note}")?;
                }
                Ok(())
            }
        }
    }
}

impl std::error::Error for ResolveError {}

/// Canonical Harn catalog with Burin's host loading and picker behavior.
#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(transparent)]
pub struct ProviderCatalog(pub harn_provider_catalog::ProviderCatalogArtifact);
pub use burin_host_core::route_readiness::RouteProbe;
pub use burin_host_core::ModelRoute as ReadinessSuggestion;

impl std::ops::Deref for ProviderCatalog {
    type Target = harn_provider_catalog::ProviderCatalogArtifact;
    fn deref(&self) -> &Self::Target {
        &self.0
    }
}

impl std::ops::DerefMut for ProviderCatalog {
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.0
    }
}

impl ProviderCatalog {
    pub fn from_json_str(source: &str) -> serde_json::Result<Self> {
        serde_json::from_str(source)
    }

    /// Load a catalog, distinguishing "not there" from "there and unreadable".
    ///
    /// The two are different facts about the machine and only one of them is
    /// the caller's problem. Collapsing them into `None` is what let a catalog
    /// that failed to deserialize be reported as an unknown model alias: the
    /// file was found and read, the schema had drifted, and the message sent
    /// the reader to the model selector, which was the one thing that was
    /// correct (bc#8162).
    pub fn try_load(path: impl AsRef<Path>) -> Result<Self, CatalogLoadError> {
        let path = path.as_ref();
        let text = match std::fs::read_to_string(path) {
            Ok(text) => text,
            Err(_) => return Err(CatalogLoadError::Missing),
        };
        Self::from_json_str(&text).map_err(|error| CatalogLoadError::Unreadable {
            path: path.display().to_string(),
            detail: error.to_string(),
        })
    }

    pub fn try_load_for_project(project_root: &str) -> Result<Self, CatalogLoadError> {
        Self::try_load(resolve_provider_catalog_path(project_root))
    }

    /// The lossy form, kept for readers that only present what is there.
    ///
    /// A label, a picker, or a setup guide has nothing useful to say about a
    /// parse error and correctly renders the same way for both causes. Anything
    /// that produces a [`ResolveError`] must use [`Self::try_load`] instead, so
    /// the cause survives into the verdict.
    pub fn load(path: impl AsRef<Path>) -> Option<Self> {
        Self::try_load(path).ok()
    }

    pub fn load_for_project(project_root: &str) -> Option<Self> {
        Self::load(resolve_provider_catalog_path(project_root))
    }

    /// Build picker rows from catalog aliases. Alias order is preserved so Harn
    /// remains the presentation authority; variants are prepended because they
    /// are the catalog's semantic shortcuts for common user intent.
    pub fn picker_entries(
        &self,
        project_root: &str,
        durable: Option<&dyn provider_env::DurableCredentialSource>,
    ) -> Vec<ModelPickerEntry> {
        self.picker_entries_with_readiness(
            &PickerHostReadiness::resolve(project_root, self, durable),
            None,
        )
    }

    /// Build picker rows with an explicit host readiness snapshot. A retired
    /// model is listed only when it is `current_route` (`provider:model_id`).
    pub fn picker_entries_with_readiness(
        &self,
        readiness: &PickerHostReadiness,
        current_route: Option<&str>,
    ) -> Vec<ModelPickerEntry> {
        picker::entries(self, readiness, current_route)
    }

    pub fn family_selection(
        &self,
        family_id: &str,
        coordinates: &BTreeMap<String, String>,
    ) -> Option<ModelFamilySelection> {
        let family = self.families.iter().find(|family| family.id == family_id)?;
        if coordinates.len() != family.dimensions.len() {
            return None;
        }

        let mut model_id = family.model_id.as_deref();
        let mut reasoning_effort = None;
        for dimension in &family.dimensions {
            let coordinate = coordinates.get(&dimension.key)?;
            let value = dimension
                .ordered_values
                .iter()
                .find(|value| value.value == *coordinate)?;
            match dimension.kind {
                ModelFamilyDimensionKind::Model => {
                    model_id = value.model_id.as_deref().or(model_id)
                }
                ModelFamilyDimensionKind::ReasoningEffort => {
                    reasoning_effort = Some(value.value.as_str())
                }
            }
        }

        let model_id = model_id?;
        let model = catalog_model_by_provider_id(self, &family.provider, model_id)?;
        if reasoning_effort.is_some_and(|effort| {
            !model
                .reasoning
                .effort_levels
                .iter()
                .any(|supported| supported == effort)
        }) {
            return None;
        }
        Some(ModelFamilySelection {
            provider: family.provider.clone(),
            model_id: model_id.to_string(),
            reasoning_effort: reasoning_effort.map(str::to_string),
        })
    }

    pub fn family_cells(&self, family_id: &str) -> Vec<ModelFamilyCell> {
        let Some(family) = self.families.iter().find(|family| family.id == family_id) else {
            return Vec::new();
        };
        let coordinates =
            family
                .dimensions
                .iter()
                .fold(vec![BTreeMap::new()], |coordinates, dimension| {
                    coordinates
                        .into_iter()
                        .flat_map(|existing| {
                            dimension.ordered_values.iter().map(move |value| {
                                let mut coordinate = existing.clone();
                                coordinate.insert(dimension.key.clone(), value.value.clone());
                                coordinate
                            })
                        })
                        .collect()
                });
        coordinates
            .into_iter()
            .map(|coordinates| ModelFamilyCell {
                selection: self.family_selection(family_id, &coordinates),
                coordinates,
            })
            .collect()
    }

    pub fn family_presets(&self) -> Vec<ResolvedModelFamilyPreset> {
        self.families
            .iter()
            .flat_map(|family| {
                family.presets.iter().filter_map(|preset| {
                    let selection = self.family_selection(&family.id, &preset.coordinates)?;
                    Some(ResolvedModelFamilyPreset {
                        family_id: family.id.clone(),
                        family_label: family.label.clone(),
                        id: preset.id.clone(),
                        label: preset.label.clone(),
                        plain_blurb: preset.plain_blurb.clone(),
                        coordinates: preset.coordinates.clone(),
                        selection,
                    })
                })
            })
            .collect()
    }
}

pub use harn_provider_catalog::{
    AutomaticModelEligibilityDecision, AutomaticModelEligibilitySchema, CatalogAlias, CatalogModel,
    CatalogModelFamily, CatalogProvider, CatalogVariant, DeprecationStatus,
    ModelAvailabilityStatus, ModelEligibilityMeasurementKind,
    ModelFamilyDimensionDef as CatalogModelFamilyDimension, ModelFamilyDimensionKind,
    ModelFamilyPresetDef as CatalogModelFamilyPreset,
    ModelFamilyValueDef as CatalogModelFamilyValue, ProviderClassification,
};

/// Resolve `model` from the bundled catalog under `project_root`.
///
/// Precedence, in one place because every surface must agree on it: the
/// explicit selector, then the ambient `HARN_LLM_*` pin, then the
/// catalog-owned default.
pub fn resolve_model(
    project_root: &str,
    model: Option<&str>,
) -> Result<ResolvedModel, ResolveError> {
    if let Some(requested) = model.map(str::trim).filter(|m| !m.is_empty()) {
        // A catalog that is present and unparseable must not fall through to
        // the alias arms. They would report the caller's model as unknown when
        // the model was never looked up at all.
        // Without a catalog no provider prefix can be checked, so
        // `anthropic:claude-…` would read as a local `name:tag` and be sent to
        // Ollama. Refuse instead of guessing.
        let catalog = match ProviderCatalog::try_load_for_project(project_root) {
            Ok(catalog) => catalog,
            Err(CatalogLoadError::Missing) => {
                return Err(ResolveError::CatalogUnavailable {
                    project_root: project_root.to_string(),
                });
            }
            Err(CatalogLoadError::Unreadable { path, detail }) => {
                return Err(ResolveError::CatalogUnreadable { path, detail });
            }
        };
        let resolved = resolve_from_catalog(&catalog, requested)?;
        model_catalog_selector::admit_local_passthrough(&catalog, requested, &resolved, || {
            let inventory = LocalModelInventory::probe(project_root, &catalog);
            catalog.local_model_installed(&inventory, DEFAULT_PASSTHROUGH_PROVIDER, requested)
        })?;
        return Ok(resolved);
    }
    resolve_default_model(project_root)
}

/// Pre-flight the provider's API key from the bundled catalog metadata.
///
/// `durable` supplies the last hop of the credential precedence order. Pass the
/// caller's credential store; `None` limits the check to the environment and
/// dotenv steps and will report a store-only credential as missing.
pub fn preflight_provider_key(
    project_root: &str,
    provider: &str,
    durable: Option<&dyn provider_env::DurableCredentialSource>,
) -> Result<(), ResolveError> {
    let Some(catalog) = ProviderCatalog::load_for_project(project_root) else {
        return Ok(());
    };
    preflight_provider_key_with_catalog(project_root, &catalog, provider, durable)
}

pub fn preflight_provider_key_with_catalog(
    project_root: &str,
    catalog: &ProviderCatalog,
    provider: &str,
    durable: Option<&dyn provider_env::DurableCredentialSource>,
) -> Result<(), ResolveError> {
    let Some(entry) = catalog.providers.iter().find(|p| p.id == provider) else {
        return Ok(());
    };
    if provider_has_direct_supply(project_root, entry, durable) {
        Ok(())
    } else {
        let env_vars = entry.auth.env.clone();
        Err(ResolveError::MissingApiKey {
            provider: provider.to_string(),
            env_vars,
        })
    }
}

/// Whether the provider's credential is supplied by any step of the documented
/// precedence order.
///
/// The order itself belongs to `provider_env::resolve_credential`, which the
/// `credentials.get` host op also uses. This function only decides which
/// providers need a credential at all; it must not re-implement where one may
/// come from, or preflight and `credentials.get` drift apart again.
///
/// The store account for a provider is its catalog id — the same key
/// `burin headless keys set <provider>` writes.
fn provider_has_direct_supply(
    project_root: &str,
    provider: &CatalogProvider,
    durable: Option<&dyn provider_env::DurableCredentialSource>,
) -> bool {
    let auth = &provider.auth;
    if !auth.required || auth.env.is_empty() {
        return true;
    }
    provider_env::credential_is_available(project_root, &provider.id, &auth.env, durable)
}

/// Whether any hosted provider has a credential under the documented
/// precedence order. Which providers are hosted, and which names unlock each,
/// is the shared first-run rule in `burin_host_core::first_run`.
pub fn hosted_credential_available(
    project_root: &str,
    catalog: &ProviderCatalog,
    durable: Option<&dyn provider_env::DurableCredentialSource>,
) -> bool {
    !configured_hosted_providers(project_root, catalog, durable).is_empty()
}

/// Named hosted credentials under the same precedence as turn preflight.
pub fn configured_hosted_providers(
    project_root: &str,
    catalog: &ProviderCatalog,
    durable: Option<&dyn provider_env::DurableCredentialSource>,
) -> Vec<String> {
    burin_host_core::first_run::hosted_credential_sets(&catalog.providers)
        .into_iter()
        .filter(|set| {
            provider_env::credential_is_available(project_root, &set.provider, &set.names, durable)
        })
        .map(|set| set.provider)
        .collect()
}

fn catalog_model_by_provider_id<'a>(
    catalog: &'a ProviderCatalog,
    provider: &str,
    model_id: &str,
) -> Option<&'a CatalogModel> {
    catalog
        .models
        .iter()
        .find(|entry| entry.provider == provider && entry.id == model_id)
        .or_else(|| {
            catalog.models.iter().find(|entry| {
                entry.provider == provider && entry.wire_model.as_deref() == Some(model_id)
            })
        })
}

fn alias_to_resolved(catalog: &ProviderCatalog, entry: &CatalogAlias) -> ResolvedModel {
    resolved_from_parts(
        entry.provider.clone(),
        entry.model_id.clone(),
        catalog_model_by_provider_id(catalog, &entry.provider, &entry.model_id),
        non_empty_owned(entry.tool_format.as_deref()),
    )
}

fn variant_to_resolved(catalog: &ProviderCatalog, entry: &CatalogVariant) -> ResolvedModel {
    resolved_from_parts(
        entry.provider.clone(),
        entry.model_id.clone(),
        catalog_model_by_provider_id(catalog, &entry.provider, &entry.model_id),
        None,
    )
}

fn resolved_from_model(model: &CatalogModel) -> ResolvedModel {
    resolved_from_parts(model.provider.clone(), model.id.clone(), Some(model), None)
}

fn resolved_from_parts(
    provider: String,
    model_id: String,
    model: Option<&CatalogModel>,
    tool_format_override: Option<String>,
) -> ResolvedModel {
    ResolvedModel {
        provider,
        model_id,
        tool_format: tool_format_override.or_else(|| model_tool_format(model)),
        context_window: model.map(|m| m.context_window),
        runtime_context_window: model.and_then(|m| m.runtime_context_window),
        logical_model: model.and_then(|m| m.logical_model.clone()),
        route_substituted_from: None,
    }
}

fn model_tool_format(model: Option<&CatalogModel>) -> Option<String> {
    let support = &model?.tool_support;
    if let Some(format) = non_empty_owned(support.preferred_format.as_deref()) {
        return Some(format);
    }
    if support.native {
        return Some("native".to_string());
    }
    if support.text {
        return Some("json".to_string());
    }
    None
}

fn non_empty_owned(value: Option<&str>) -> Option<String> {
    value
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(str::to_string)
}

#[cfg(test)]
#[path = "model_catalog_route_safety_tests.rs"]
mod model_catalog_route_safety_tests;

#[cfg(test)]
#[path = "model_catalog_retirement_tests.rs"]
mod model_catalog_retirement_tests;

#[cfg(any(test, feature = "test-support"))]
#[path = "model_catalog_test_fixtures.rs"]
pub mod model_catalog_test_fixtures;

#[cfg(test)]
#[path = "model_catalog_projection_tests.rs"]
mod model_catalog_projection_tests;

#[cfg(test)]
#[path = "model_catalog_credential_precedence_tests.rs"]
mod model_catalog_credential_precedence_tests;

#[path = "model_catalog_selector.rs"]
mod model_catalog_selector;

pub use model_catalog_selector::{
    ambient_model_pin, resolve_default_model, resolve_from_catalog, resolve_model_route,
};

#[cfg(test)]
#[path = "model_catalog_selector_tests.rs"]
mod model_catalog_selector_tests;

#[cfg(test)]
#[path = "model_catalog_local_inventory_tests.rs"]
mod model_catalog_local_inventory_tests;

#[cfg(test)]
#[path = "model_catalog_ambient_pin_tests.rs"]
mod model_catalog_ambient_pin_tests;

#[path = "model_catalog_selector_routes.rs"]
mod model_catalog_selector_routes;

pub use model_catalog_selector_routes::{
    build_selector_routes, render_selector_routes, SelectorRoute, SelectorRoutes,
    SELECTOR_ROUTES_SCHEMA,
};

#[cfg(test)]
mod tests {
    use super::model_catalog_test_fixtures::{
        catalog, empty_project_root, family_catalog, variant_catalog,
    };
    use super::*;
    use crate::test_env::EnvGuard;
    use serde_json::json;

    #[test]
    fn picker_entries_include_catalog_display_facts() {
        let readiness = PickerHostReadiness {
            configured_providers: Default::default(),
        };
        let entries = catalog().picker_entries_with_readiness(&readiness, None);
        let fixture = entries
            .iter()
            .find(|entry| entry.selector == "fixture-fast")
            .expect("fixture alias appears");
        assert_eq!(fixture.label, "Fixture Fast");
        assert_eq!(fixture.provider_display, "Fixture Cloud");
        assert_eq!(fixture.badge, "unavailable");
        assert_eq!(
            fixture.unavailable_reason.as_deref(),
            Some("needs BURIN_TEST_FIXTURE_API_KEY")
        );
        assert!(fixture.detail.contains("Fixture Cloud"));
        assert!(fixture.detail.contains("128k ctx"));
        assert!(fixture.detail.contains("281/s"));
        assert!(fixture.detail.contains("820ms TTFT"));
        assert!(fixture.detail.contains("small"));
        assert!(fixture.detail.contains("tools"));
        assert!(fixture.detail.contains("vision"));
        assert!(fixture.detail.contains("$0.25/$1.5 MTok"));
        assert!(fixture.keywords.contains("fixture-fast"));
    }

    #[test]
    fn family_cells_preserve_order_and_disable_unsupported_effort() {
        let catalog = family_catalog();
        let cells = catalog.family_cells("fixture-family");

        assert_eq!(cells.len(), 4);
        assert_eq!(cells[0].coordinates["variant"], "luna");
        assert_eq!(cells[0].coordinates["effort"], "low");
        assert!(cells[0].is_enabled());
        assert_eq!(cells[3].coordinates["variant"], "sol");
        assert_eq!(cells[3].coordinates["effort"], "high");
        assert!(cells[3].is_enabled());
        assert!(!cells[2].is_enabled(), "Sol does not advertise low effort");
    }

    #[test]
    fn family_preset_resolves_to_typed_model_policy() {
        let catalog = family_catalog();
        let family = &catalog.families[0];
        let preset = &family.presets[0];
        assert_eq!(
            catalog
                .family_presets()
                .iter()
                .map(|preset| preset.id.as_str())
                .collect::<Vec<_>>(),
            ["deep"]
        );
        let selection = catalog
            .family_selection(&family.id, &preset.coordinates)
            .expect("deep preset resolves");

        assert_eq!(selection.provider, "fixture");
        assert_eq!(selection.model_id, "fixture-sol");
        assert_eq!(selection.reasoning_effort.as_deref(), Some("high"));
        assert_eq!(
            catalog.models[1].blurb.as_deref(),
            Some("Deep fixture model.")
        );
    }

    #[test]
    fn family_selection_rejects_incomplete_or_unknown_coordinates() {
        let catalog = family_catalog();
        assert!(catalog
            .family_selection(
                "fixture-family",
                &BTreeMap::from([("variant".into(), "sol".into())]),
            )
            .is_none());
        assert!(catalog
            .family_selection(
                "fixture-family",
                &BTreeMap::from([
                    ("variant".into(), "unknown".into()),
                    ("effort".into(), "high".into()),
                ]),
            )
            .is_none());
    }

    #[test]
    fn fixture_catalog_feeds_picker_and_resolver_from_project_path() {
        let _guard = EnvGuard::new(&[
            "BURIN_PROVIDER_CATALOG_PATH",
            "BURIN_PROVIDER_CATALOG",
            "BURIN_PIPELINE_DIR",
            "BURIN_PIPELINE",
            // An ambient pin outranks the catalog default, so this test must
            // clear it rather than measure the developer's own selection.
            PROVIDER_ENV,
            MODEL_ENV,
        ]);
        let dir = tempfile::TempDir::new().unwrap();
        write_catalog(dir.path(), &catalog());
        let root = dir.path().to_string_lossy().to_string();

        let loaded = ProviderCatalog::load_for_project(&root).expect("catalog loads");
        assert!(loaded
            .picker_entries(&root, None)
            .iter()
            .any(|entry| entry.selector == "fixture-fast"));

        let resolved = resolve_model(&root, Some("fixture-fast")).unwrap();
        assert_eq!(resolved.provider, "fixture");
        assert_eq!(resolved.model_id, "fixture-fast-2026");
        assert_eq!(resolved.tool_format.as_deref(), Some("json"));
        assert_eq!(resolved.context_window, Some(128_000));
        assert_eq!(resolved.runtime_context_window, None);
        assert_eq!(resolved.effective_context_window(), Some(128_000));
        assert_eq!(resolved.harn_selector(), "fixture:fixture-fast-2026");

        let default = loaded.default_model().unwrap();
        assert_eq!(default.provider, "ollama");
        assert_eq!(default.model_id, "devstral-small-2:24b");
        assert_eq!(default.tool_format.as_deref(), Some("json"));
        assert_eq!(default.context_window, Some(262_144));
        assert_eq!(default.runtime_context_window, Some(65_536));
        assert_eq!(default.effective_context_window(), Some(65_536));

        let local = resolve_model(&root, Some("devstral-small-2")).unwrap();
        assert_eq!(local.tool_format.as_deref(), Some("json"));
        assert_eq!(local.context_window, Some(262_144));
        assert_eq!(local.runtime_context_window, Some(65_536));
        assert_eq!(local.effective_context_window(), Some(65_536));
    }

    #[test]
    fn default_model_falls_back_to_local_qc_defaults_without_variants() {
        let catalog = catalog();
        let resolved = resolve_from_catalog(&catalog, "devstral-small-2").unwrap();
        let default = catalog.default_model().expect("legacy local default");
        assert_eq!(default.provider, resolved.provider);
        assert_eq!(default.model_id, resolved.model_id);
        assert_eq!(default.context_window, resolved.context_window);
        assert_eq!(
            default.runtime_context_window,
            resolved.runtime_context_window
        );
    }

    #[test]
    fn picker_entries_prefer_availability_over_catalog_storage_order() {
        let catalog = variant_catalog();
        let readiness = PickerHostReadiness {
            configured_providers: ["llamacpp".into()].into_iter().collect(),
        };
        let entries = catalog.picker_entries_with_readiness(&readiness, None);
        let balanced = entries
            .iter()
            .find(|entry| entry.selector == "balanced")
            .expect("balanced variant");
        assert_eq!(balanced.label, "Balanced");
        assert!(balanced
            .detail
            .contains("Default hosted cost/quality route"));
        assert!(balanced.detail.contains("Fixture Fast"));
        assert!(balanced.detail.contains("Fixture Cloud"));
        assert!(balanced.detail.contains("$0.25/$1.5 MTok"));

        let local = entries
            .iter()
            .find(|entry| entry.selector == "local")
            .expect("local variant");
        assert_eq!(local.label, "Local");
        assert_eq!(local.availability, ModelPickerAvailability::LocalInstalled);
        assert!(local.detail.contains("Best local/offline model route"));
        assert!(local.detail.contains("Qwen3.6 35B GGUF"));
        assert!(local.detail.contains("llama.cpp"));
        assert!(local.detail.contains("80k runtime ctx"));
        assert!(local.detail.contains("tools"));

        let local_idx = entries
            .iter()
            .position(|entry| entry.selector == "local")
            .unwrap();
        let balanced_idx = entries
            .iter()
            .position(|entry| entry.selector == "balanced")
            .unwrap();
        assert!(
            local_idx < balanced_idx,
            "usable local routes sort ahead of unavailable hosted rows"
        );
    }

    #[test]
    fn default_model_requires_catalog_automatic_eligibility() {
        let catalog = variant_catalog();
        let default = catalog.default_model().expect("balanced variant default");
        assert_eq!(default.provider, "fixture");
        assert_eq!(default.model_id, "fixture-fast-2026");
        assert_eq!(default.tool_format.as_deref(), Some("json"));
        assert_eq!(default.context_window, Some(128_000));
        assert_eq!(default.runtime_context_window, None);
        assert_eq!(default.effective_context_window(), Some(128_000));

        let resolved = resolve_from_catalog(&catalog, "local").expect("local variant");
        assert_eq!(resolved.provider, "llamacpp");
        assert_eq!(resolved.model_id, "qwen3.6-35b-a3b-ud-q4-k-xl");
    }

    #[test]
    fn unmeasured_balanced_label_cannot_become_the_default() {
        let mut catalog = variant_catalog();
        catalog
            .variants
            .iter_mut()
            .find(|variant| variant.id == "balanced")
            .expect("balanced picker variant")
            .automatic_eligibility = None;

        let default = catalog.default_model().expect("local fallback");
        assert_eq!(default.provider, "llamacpp");
        assert_eq!(default.model_id, "qwen3.6-35b-a3b-ud-q4-k-xl");
    }

    #[test]
    fn automatic_default_requires_tool_fidelity_and_provider_health_receipts() {
        let mut catalog = variant_catalog();
        catalog
            .variants
            .iter_mut()
            .find(|variant| variant.id == "balanced")
            .expect("balanced picker variant")
            .automatic_eligibility
            .as_mut()
            .expect("automatic eligibility")
            .receipts
            .retain(|receipt| receipt.kind != ModelEligibilityMeasurementKind::ProviderHealth);

        let default = catalog.default_model().expect("local fallback");
        assert_eq!(default.provider, "llamacpp");
        assert_eq!(default.model_id, "qwen3.6-35b-a3b-ud-q4-k-xl");
    }

    #[test]
    fn automatic_default_rejects_incomplete_measurement_provenance() {
        let mut catalog = variant_catalog();
        catalog
            .variants
            .iter_mut()
            .find(|variant| variant.id == "balanced")
            .expect("balanced picker variant")
            .automatic_eligibility
            .as_mut()
            .expect("automatic eligibility")
            .receipts[0]
            .observed_at
            .clear();

        let default = catalog.default_model().expect("local fallback");
        assert_eq!(default.provider, "llamacpp");
        assert_eq!(default.model_id, "qwen3.6-35b-a3b-ud-q4-k-xl");
    }

    #[test]
    fn default_model_requires_catalog_model_entry() {
        let catalog = crate::model_catalog::model_catalog_test_fixtures::fixture_catalog(
            &json!({
                "providers": [
                    { "id": "ollama", "classification": "local", "auth": { "required": false, "env": [] } }
                ],
                "models": [],
                "aliases": [],
                "qc_defaults": {
                    "ollama": "missing-model:latest"
                }
            })
            .to_string(),
        )
        .unwrap();

        assert!(catalog.default_model().is_none());
    }

    #[test]
    fn omitted_model_requires_catalog_owned_default() {
        let _guard = EnvGuard::new(&[
            "BURIN_PROVIDER_CATALOG_PATH",
            "BURIN_PROVIDER_CATALOG",
            PROVIDER_ENV,
            MODEL_ENV,
        ]);
        std::env::set_var(
            "BURIN_PROVIDER_CATALOG_PATH",
            "/missing/provider-catalog.json",
        );
        let err = resolve_model("/missing/catalog", None).expect_err("no default without catalog");
        assert!(matches!(err, ResolveError::CatalogUnavailable { .. }));
    }

    /// THE FALSIFIER for bc#8162.
    ///
    /// A catalog that is present and fails to deserialize used to be swallowed
    /// into `None`, so resolution fell through to the alias arms and reported
    /// the caller's model as "not in the provider catalog". The catalog was
    /// found and read; the model was never looked up. Every headless fixture on
    /// a branch predating the test-catalog normalizer failed this way, and the
    /// message sent each reader to the model selector, which was the one thing
    /// that was correct.
    #[test]
    fn an_unparseable_catalog_is_not_an_unknown_alias() {
        let _guard = EnvGuard::new(&[
            "BURIN_PROVIDER_CATALOG_PATH",
            "BURIN_PROVIDER_CATALOG",
            "BURIN_PIPELINE_DIR",
            "BURIN_PIPELINE",
            PROVIDER_ENV,
            MODEL_ENV,
        ]);
        let dir = tempfile::TempDir::new().unwrap();
        // Syntactically valid JSON whose shape the catalog type rejects, by a
        // type mismatch on a field that is present. `ProviderCatalog` is a
        // `serde(transparent)` newtype over the Harn artifact, which carries
        // `deny_unknown_fields` and leaves nine fields without a default, so a
        // SPARSE catalog fails here too. That second shape is covered by
        // `a_catalog_missing_a_required_field_names_the_field`; this case keeps
        // the mismatch direction. Either way the loader must not turn the
        // failure into a claim about the caller's model.
        write_catalog_text(dir.path(), &json!({ "models": "not-a-list" }).to_string());
        let root = dir.path().to_string_lossy().to_string();

        let err = resolve_model(&root, Some("fixture-fast"))
            .expect_err("an unreadable catalog cannot resolve a model");
        assert!(
            matches!(err, ResolveError::CatalogUnreadable { .. }),
            "expected CatalogUnreadable, got {err:?}"
        );
        assert_eq!(err.code(), "model_catalog_unreadable");

        // The message must name the schema problem, not the caller's model.
        let message = err.to_string();
        assert!(
            !message.contains("fixture-fast"),
            "the message must not blame the requested model: {message}"
        );
        assert!(
            message.contains("provider-catalog.json"),
            "the message must name the file it could not read: {message}"
        );

        // The default path answers the same way, so a run that named no model
        // does not get told the catalog is absent when it is merely unreadable.
        let default_err = resolve_default_model(&root)
            .expect_err("an unreadable catalog cannot supply a default either");
        assert!(
            matches!(default_err, ResolveError::CatalogUnreadable { .. }),
            "expected CatalogUnreadable, got {default_err:?}"
        );

        // THE DIRECTION CONTROL. A VALID catalog at the same kind of path still
        // resolves, so the new arm is keyed on unparseability rather than on
        // having written a catalog at all. The absent-catalog arm keeps its own
        // coverage in `omitted_model_requires_catalog_owned_default`; asserting
        // it here would measure ambient catalog-path resolution instead, since a
        // nonexistent project root still finds the repository's own catalog.
        let good = tempfile::TempDir::new().unwrap();
        write_catalog(good.path(), &catalog());
        let good_root = good.path().to_string_lossy().to_string();
        assert_eq!(
            resolve_model(&good_root, Some("fixture-fast"))
                .expect("a valid catalog still resolves")
                .provider,
            "fixture"
        );
    }

    /// Issue #8162 ask 3, in the shape the incident actually produced.
    ///
    /// The reported failures were sparse fixture catalogs against a stricter
    /// artifact schema, not type mismatches. `ProviderCatalog` is a transparent
    /// newtype over `harn_provider_catalog::ProviderCatalogArtifact`, which
    /// declares `deny_unknown_fields` and gives no default to `schema_version`,
    /// `schema`, `generated_by`, `providers`, `models`, `aliases`, `variants`,
    /// `families` or `qc_defaults`. Dropping any one of them must reach the
    /// unreadable arm and say which field is missing, because the point of the
    /// arm is to send the reader to the catalog rather than the model selector.
    #[test]
    fn a_catalog_missing_a_required_field_names_the_field() {
        let _guard = EnvGuard::new(&[
            "BURIN_PROVIDER_CATALOG_PATH",
            "BURIN_PROVIDER_CATALOG",
            "BURIN_PIPELINE_DIR",
            "BURIN_PIPELINE",
            PROVIDER_ENV,
            MODEL_ENV,
        ]);
        let dir = tempfile::TempDir::new().unwrap();
        // Every required field but `families`, so the only thing wrong with
        // this catalog is the one omission the assertion names.
        write_catalog_text(
            dir.path(),
            &json!({
                "schema_version": 1,
                "schema": "provider-catalog",
                "generated_by": "test",
                "providers": [],
                "models": [],
                "aliases": [],
                "variants": [],
                "qc_defaults": {},
            })
            .to_string(),
        );
        let root = dir.path().to_string_lossy().to_string();

        let err = resolve_model(&root, Some("fixture-fast"))
            .expect_err("a catalog missing a required field cannot resolve a model");
        assert!(
            matches!(err, ResolveError::CatalogUnreadable { .. }),
            "expected CatalogUnreadable, got {err:?}"
        );
        assert_eq!(err.code(), "model_catalog_unreadable");

        let message = err.to_string();
        assert!(
            message.contains("families"),
            "the message must name the missing field: {message}"
        );
        assert!(
            !message.contains("fixture-fast"),
            "the message must not blame the requested model: {message}"
        );
    }

    #[test]
    fn resolves_raw_model_id_back_to_its_alias_provider() {
        let resolved = resolve_from_catalog(&catalog(), "fixture-fast-2026").expect("model id");
        assert_eq!(resolved.provider, "fixture");
        assert_eq!(resolved.model_id, "fixture-fast-2026");
        assert_eq!(resolved.tool_format.as_deref(), Some("json"));
    }

    #[test]
    fn resolves_catalog_model_id_without_alias_and_provider_selector() {
        let catalog = crate::model_catalog::model_catalog_test_fixtures::fixture_catalog(
            &json!({
                "providers": [
                    { "id": "fixture", "classification": "hosted", "auth": { "required": false, "env": [] } }
                ],
                "models": [
                    { "id": "vendor/model-without-alias", "provider": "fixture" }
                ],
                "aliases": []
            })
            .to_string(),
        )
        .unwrap();

        let model =
            resolve_from_catalog(&catalog, "vendor/model-without-alias").expect("catalog model id");
        assert_eq!(model.provider, "fixture");
        assert_eq!(model.model_id, "vendor/model-without-alias");
        assert_eq!(model.tool_format, None);
        assert_eq!(model.effective_context_window(), Some(0));

        let selector = resolve_from_catalog(&catalog, "fixture:vendor/model-without-alias")
            .expect("provider selector");
        assert_eq!(selector.provider, "fixture");
        assert_eq!(selector.model_id, "vendor/model-without-alias");
        assert_eq!(selector.tool_format, None);
        assert_eq!(selector.effective_context_window(), Some(0));
    }

    #[test]
    fn local_tags_still_pass_through() {
        let local = resolve_from_catalog(&catalog(), "some-local-tag:latest").unwrap();
        assert_eq!(local.provider, DEFAULT_PASSTHROUGH_PROVIDER);
        assert_eq!(local.model_id, "some-local-tag:latest");
        assert_eq!(local.tool_format, None);

        let namespaced = resolve_from_catalog(&catalog(), "library/some-local-tag:latest")
            .expect("namespaced local tag");
        assert_eq!(namespaced.provider, DEFAULT_PASSTHROUGH_PROVIDER);
        assert_eq!(namespaced.model_id, "library/some-local-tag:latest");
    }

    #[test]
    fn unresolvable_qualified_selector_fails_closed_instead_of_reaching_ollama() {
        // The regression this guards: `vendor/some-model` used to be handed to
        // the local passthrough provider, so the run died on a refused
        // connection to 127.0.0.1:11434 and reported Ollama rather than the
        // selector that was actually wrong.
        let err = resolve_from_catalog(&catalog(), "vendor/some-model")
            .expect_err("unresolvable qualified selector must fail closed");
        assert!(
            matches!(err, ResolveError::UnresolvedSelector { .. }),
            "expected UnresolvedSelector, got {err:?}"
        );
        assert_eq!(err.code(), "model_selector_unresolved");
        assert!(
            !format!("{err}").contains(DEFAULT_PASSTHROUGH_PROVIDER),
            "the message must name the selector, not the passthrough provider"
        );
    }

    #[test]
    fn unknown_bare_token_errors() {
        let err = resolve_from_catalog(&catalog(), "gpt4o-typo")
            .expect_err("bare unknown token must error");
        assert!(matches!(err, ResolveError::UnknownAlias { .. }));
    }

    #[test]
    fn an_explicit_selector_without_a_catalog_is_refused_not_sent_to_ollama() {
        let guard = EnvGuard::new(&["BURIN_PROVIDER_CATALOG_PATH", "BURIN_PROVIDER_CATALOG"]);
        guard.set(
            "BURIN_PROVIDER_CATALOG_PATH",
            "/missing/provider-catalog.json",
        );
        for selector in ["anthropic:claude-sonnet-5-5", "qwen3.6:35b"] {
            let err = resolve_model("/missing/catalog", Some(selector))
                .expect_err("no catalog means no provider can be checked");
            assert!(
                matches!(err, ResolveError::CatalogUnavailable { .. }),
                "{selector}: {err:?}"
            );
        }
    }

    #[test]
    fn preflight_checks_declared_key_env() {
        let dir = empty_project_root();
        let root = dir.path().to_str().unwrap();
        let catalog = catalog();
        let _guard = EnvGuard::new(&["BURIN_TEST_FIXTURE_API_KEY"]);
        let err = preflight_provider_key_with_catalog(root, &catalog, "fixture", None)
            .expect_err("missing key must error");
        assert!(matches!(err, ResolveError::MissingApiKey { .. }));

        std::env::set_var("BURIN_TEST_FIXTURE_API_KEY", "sk-test");
        assert!(preflight_provider_key_with_catalog(root, &catalog, "fixture", None).is_ok());
        assert!(preflight_provider_key_with_catalog(root, &catalog, "ollama", None).is_ok());
        assert!(preflight_provider_key_with_catalog(root, &catalog, "bedrock", None).is_ok());
    }

    #[test]
    fn preflight_resolves_declared_key_without_mutating_process_environment() {
        let dir = tempfile::TempDir::new().unwrap();
        write_catalog(dir.path(), &variant_catalog());
        std::fs::write(
            dir.path().join(".env"),
            "UNRELATED_API_KEY=must-not-load\nBURIN_TEST_FIXTURE_API_KEY=from-dotenv\n",
        )
        .unwrap();
        let _guard = EnvGuard::new(&[
            "BURIN_PROVIDER_CATALOG_PATH",
            "BURIN_PROVIDER_CATALOG",
            "BURIN_PIPELINE_DIR",
            "BURIN_PIPELINE",
            "BURIN_TEST_FIXTURE_API_KEY",
            "UNRELATED_API_KEY",
        ]);

        preflight_provider_key(dir.path().to_str().unwrap(), "fixture", None).unwrap();

        assert!(std::env::var("BURIN_TEST_FIXTURE_API_KEY").is_err());
        assert!(std::env::var("UNRELATED_API_KEY").is_err());
    }

    /// Write raw catalog text, so a fixture can be present and unparseable.
    fn write_catalog_text(root: &Path, text: &str) {
        crate::workspace_trust::declare_trusted_for_run(&root.to_string_lossy());
        let dir = root
            .join("Sources")
            .join("BurinCore")
            .join("Resources")
            .join("provider-catalog");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("provider-catalog.json"), text).unwrap();
    }

    fn write_catalog(root: &Path, catalog: &ProviderCatalog) {
        crate::workspace_trust::declare_trusted_for_run(&root.to_string_lossy());
        let path = crate::paths::project_provider_catalog_path(root);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, serde_json::to_string(catalog).unwrap()).unwrap();
    }
}
