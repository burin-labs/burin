//! Which model a selector names, and which route serves it.
//!
//! Split out of `model_catalog.rs` (at its length cap) as one coherent unit:
//! catalog resolution, the fail-closed refusal of an unresolvable
//! provider-qualified selector, and the credential-aware reroute between routes
//! that serve the same `logical_model`.

use super::*;

impl ProviderCatalog {
    /// The catalog entry a selected `provider:model` displays as.
    pub fn model_for_display(&self, provider: &str, model_id: &str) -> Option<&CatalogModel> {
        catalog_model_by_provider_id(self, provider, model_id)
    }

    /// Project host observations through the same readiness policy as the IDE.
    pub fn route_readiness(
        &self,
        project_root: &str,
        model: &ResolvedModel,
        automatic: bool,
        local_probe: burin_host_core::route_readiness::RouteProbe,
        durable: Option<&dyn provider_env::DurableCredentialSource>,
    ) -> burin_host_core::route_readiness::RouteReadiness {
        let host = PickerHostReadiness::resolve(project_root, self, durable);
        burin_host_core::HostCoreCatalog::from_catalog(self.0.clone()).route_readiness(
            burin_host_core::route_readiness::RouteFacts {
                provider: model.provider.clone(),
                model_id: model.model_id.clone(),
                automatic,
                local_probe,
                keyed_providers: host.configured_providers.into_iter().collect(),
            },
        )
    }

    /// The catalog's local default, restricted by measured installed inventory.
    /// `burin_host_core` owns this rule for every surface, so the terminal and
    /// the IDE cannot pick different models from the same runtime. An empty
    /// supported inventory retains the preferred model so the caller can offer
    /// installation or the offline demo.
    pub fn default_local_model(&self, inventory: &LocalModelInventory) -> Option<ResolvedModel> {
        burin_host_core::HostCoreCatalog::from_catalog(self.0.clone())
            .select_default_model(
                burin_host_core::DefaultModelSupply::Local,
                inventory.entries(),
            )
            .expect("probed inventory has one entry per catalog provider and no blank ids")
            .map(Into::into)
    }

    /// The catalog's recommended local model whatever is installed. The
    /// terminal names it when selection settled for another installed model.
    pub fn recommended_local_model(&self) -> Option<ResolvedModel> {
        burin_host_core::HostCoreCatalog::from_catalog(self.0.clone())
            .recommended_local_model()
            .map(Into::into)
    }

    /// `None` means the runtime was not measured, not that the model is absent.
    pub fn local_model_installed(
        &self,
        inventory: &LocalModelInventory,
        provider: &str,
        model_id: &str,
    ) -> Option<bool> {
        let membership = burin_host_core::HostCoreCatalog::from_catalog(self.0.clone())
            .contains(
                provider.to_owned(),
                model_id.to_owned(),
                inventory.entries(),
            )
            .expect("probed inventory has one entry per catalog provider and no blank ids");
        match membership {
            burin_host_core::ModelMembership::Unknown => None,
            burin_host_core::ModelMembership::Installed => Some(true),
            burin_host_core::ModelMembership::Absent => Some(false),
        }
    }

    /// Resolve the catalog-owned default model.
    ///
    /// Harn's provider export marks at most one measured variant as eligible
    /// for automatic selection. Picker labels are never default policy.
    pub fn default_model(&self) -> Option<ResolvedModel> {
        burin_host_core::HostCoreCatalog::from_catalog(self.0.clone())
            .select_default_model(burin_host_core::DefaultModelSupply::Catalog, Vec::new())
            .expect("empty inventory is valid")
            .map(Into::into)
    }

    pub fn automatic_variant(&self) -> Option<&CatalogVariant> {
        burin_host_core::automatic_variant(&self.0)
    }

    pub fn default_model_for_provider(&self, provider: &str) -> Option<ResolvedModel> {
        burin_host_core::HostCoreCatalog::from_catalog(self.0.clone())
            .default_model_for_provider(provider)
            .map(Into::into)
    }

    pub fn default_variant(&self, id: &str) -> Option<ResolvedModel> {
        burin_host_core::HostCoreCatalog::from_catalog(self.0.clone())
            .default_variant(id)
            .map(Into::into)
    }
}

/// Resolve a selector to the provider route a run would actually use.
///
/// This is the single owner of "which model does this selector mean here": it
/// applies catalog resolution, the provider credential preflight, and the
/// same-`logical_model` reroute, and it does not touch process state. Every
/// surface that needs the answer, including the headless engine and the
/// `resolve-model` probe the eval driver calls
/// before launch — goes through this function, so the driver cannot approve a
/// selector the run will then reject.
pub fn resolve_model_route(
    project_root: &str,
    model: Option<&str>,
    durable: Option<&dyn provider_env::DurableCredentialSource>,
) -> Result<ResolvedModel, ResolveError> {
    let resolved = resolve_model(project_root, model)?;
    match preflight_provider_key(project_root, &resolved.provider, durable) {
        Ok(()) => Ok(resolved),
        Err(missing @ ResolveError::MissingApiKey { .. }) => {
            match reroute_to_credentialed_equivalent(project_root, &resolved, durable) {
                Some(rerouted) => {
                    eprintln!(
                        "burin: provider '{}' has no credential; serving the same model over \
                         '{}' as '{}'.",
                        resolved.provider, rerouted.provider, rerouted.model_id
                    );
                    Ok(rerouted)
                }
                None => Err(missing),
            }
        }
        Err(other) => Err(other),
    }
}

/// The complete ambient Harn pin, if both halves are set.
///
/// Half a pin is not a selection. Hosts apply the pair together from the saved
/// user choice, so a lone provider is leftover state, not an instruction.
pub fn ambient_model_pin() -> Option<(String, String)> {
    let read = |name: &str| {
        std::env::var(name)
            .ok()
            .map(|value| value.trim().to_string())
            .filter(|value| !value.is_empty())
    };
    Some((read(PROVIDER_ENV)?, read(MODEL_ENV)?))
}

/// What a run gets when the caller named no model.
///
/// The ambient pin comes first because the host already applied the operator's
/// saved explicit choice to it before dispatch. Answering the catalog default
/// here instead is how the `resolve-model` probe came to report one model while
/// the run it was clearing used another.
///
/// A pin is a typed provider/model pair, so it is never re-parsed as a selector
/// string: doing that would send an uncatalogued provider down the local
/// passthrough arm and silently swap the model.
pub fn resolve_default_model(project_root: &str) -> Result<ResolvedModel, ResolveError> {
    let catalog = match ProviderCatalog::try_load_for_project(project_root) {
        Ok(catalog) => Some(catalog),
        Err(CatalogLoadError::Missing) => None,
        // Same rule as the explicit-selector path: an unreadable catalog is
        // schema drift, not an absent catalog, and reporting it as absent sends
        // the reader to set an env var that is already set correctly.
        Err(CatalogLoadError::Unreadable { path, detail }) => {
            return Err(ResolveError::CatalogUnreadable { path, detail });
        }
    };
    if let Some((provider, model_id)) = ambient_model_pin() {
        let entry = catalog
            .as_ref()
            .and_then(|catalog| catalog_model_by_provider_id(catalog, &provider, &model_id));
        if let Some(entry) = entry {
            require_active_model(entry, &format!("{provider}:{model_id}"))?;
        }
        return Ok(resolved_from_parts(provider, model_id, entry, None));
    }

    let catalog = catalog.ok_or_else(|| ResolveError::CatalogUnavailable {
        project_root: project_root.to_string(),
    })?;
    let selected = catalog
        .default_model()
        .ok_or(ResolveError::MissingDefaultModel)?;
    if catalog.providers.iter().any(|provider| {
        provider.id == selected.provider
            && matches!(provider.classification, ProviderClassification::Local)
    }) {
        let inventory = LocalModelInventory::probe(project_root, &catalog);
        let local = catalog
            .default_local_model(&inventory)
            .ok_or(ResolveError::NoAutomaticModelReady)?;
        // The shared selector may return an uninstalled recommendation so a
        // first-run UI can offer installation. Execution needs measured supply.
        return if catalog.local_model_installed(&inventory, &local.provider, &local.model_id)
            == Some(true)
        {
            Ok(local)
        } else {
            Err(ResolveError::NoAutomaticModelReady)
        };
    }
    Ok(selected)
}

/// Find a credentialed route to the same `logical_model` as `resolved`.
///
/// The catalog declares `logical_model` as the shared identity of one model
/// across the routes that serve it, so moving between those routes preserves
/// the model the caller asked for and changes only who proxies it. That is the
/// one substitution that is honest to make on the caller's behalf; swapping in
/// a *different* model (the local passthrough provider) is not, and is refused
/// during resolution instead.
///
/// Deterministic order: the direct route (no `served_variant`) before a
/// proxied variant, then by `served_variant`, `provider`, and `id`, so the same
/// catalog and the same credentials always pick the same row.
fn reroute_to_credentialed_equivalent(
    project_root: &str,
    resolved: &ResolvedModel,
    durable: Option<&dyn provider_env::DurableCredentialSource>,
) -> Option<ResolvedModel> {
    let logical = resolved
        .logical_model
        .as_deref()
        .filter(|v| !v.is_empty())?;
    let catalog = ProviderCatalog::load_for_project(project_root)?;
    let mut candidates: Vec<&CatalogModel> = catalog
        .models
        .iter()
        .filter(|entry| {
            entry.logical_model.as_deref() == Some(logical)
                && !(entry.provider == resolved.provider && entry.id == resolved.model_id)
                && require_active_model(entry, &entry.id).is_ok()
        })
        .collect();
    candidates.sort_by(|left, right| {
        let key = |entry: &CatalogModel| {
            (
                entry.served_variant.is_some(),
                entry.served_variant.clone().unwrap_or_default(),
                entry.provider.clone(),
                entry.id.clone(),
            )
        };
        key(left).cmp(&key(right))
    });
    let substituted_from = resolved.harn_selector();
    for candidate in candidates {
        if preflight_provider_key_with_catalog(project_root, &catalog, &candidate.provider, durable)
            .is_ok()
        {
            let mut rerouted = resolved_from_model(candidate);
            rerouted.route_substituted_from = Some(substituted_from);
            return Some(rerouted);
        }
    }
    None
}

/// Resolve a requested alias/model-id against an optional catalog.
/// Resolve `requested` against the catalog, refusing rows the catalog marks
/// retired.
///
/// Retirement policy lives in the generated catalog's `deprecation.status`, not
/// in this host: there is no hard-coded list of retired ids here or anywhere
/// else in Burin. Selection is refused once, at this seam, so every new-run
/// caller (TUI startup, `/model`, headless engine, delegated workers) fails at
/// config time with a message naming the successor instead of resolving and
/// then failing at dispatch against a sunset endpoint.
pub fn resolve_from_catalog(
    catalog: &ProviderCatalog,
    requested: &str,
) -> Result<ResolvedModel, ResolveError> {
    let resolved = resolve_from_catalog_allowing_retired(catalog, requested)?;
    if let Some(model) =
        catalog_model_by_provider_id(catalog, &resolved.provider, &resolved.model_id)
    {
        require_active_model(model, requested)?;
    }
    Ok(resolved)
}

pub(super) fn require_active_model(
    model: &CatalogModel,
    requested: &str,
) -> Result<(), ResolveError> {
    let deprecation = &model.deprecation;
    if deprecation.status == DeprecationStatus::Deprecated {
        return Err(ResolveError::RetiredModel {
            requested: requested.to_string(),
            model_id: model.id.clone(),
            note: deprecation.note.clone(),
            superseded_by: deprecation.superseded_by.clone(),
        });
    }
    Ok(())
}

/// Resolution without the retirement gate.
///
/// Kept separate so historical surfaces that must still map a recorded id back
/// to its catalog row (run records, eval ledger reads, replay) are not forced
/// through the new-run refusal.
pub(super) fn resolve_from_catalog_allowing_retired(
    catalog: &ProviderCatalog,
    requested: &str,
) -> Result<ResolvedModel, ResolveError> {
    if let Some((provider, model_id)) = requested.split_once(':') {
        if catalog.providers.iter().any(|entry| entry.id == provider) && !model_id.is_empty() {
            return Ok(resolved_from_parts(
                provider.to_string(),
                model_id.to_string(),
                catalog_model_by_provider_id(catalog, provider, model_id),
                None,
            ));
        }
    }
    if let Some(found) = catalog
        .variants
        .iter()
        .find(|entry| entry.id == requested)
        .map(|entry| variant_to_resolved(catalog, entry))
    {
        return Ok(found);
    }
    if let Some(found) = catalog
        .aliases
        .iter()
        .find(|entry| entry.name == requested)
        .map(|entry| alias_to_resolved(catalog, entry))
    {
        return Ok(found);
    }
    // `provider/model-ref`: the leading segment names a catalog provider.
    //
    // The generated projection carries this answer to the eval driver.
    // Without it a selector such as
    // `openrouter/openai/gpt-5.6-luna` misses every arm above and is
    // mistaken for a local Ollama tag by the passthrough below.
    //
    // Ordered after the alias-name arm on purpose: a declared alias whose
    // name contains a slash (`openai/small`) is an exact selector and must
    // not be split into an unrelated provider-scoped reference.
    if let Some((provider, model_ref)) = requested.split_once('/') {
        if !model_ref.is_empty() && catalog.providers.iter().any(|entry| entry.id == provider) {
            // A whole catalog id retains its serving provider and namespace.
            // The prefix is a transport selector only when no such id exists.
            if let Some(model) = catalog.models.iter().find(|entry| entry.id == requested) {
                return Ok(resolved_from_model(model));
            }
            if let Some(model) = catalog.models.iter().find(|entry| {
                entry.provider == provider
                    && (entry.id == model_ref
                        || entry.aliases.iter().any(|alias| alias == model_ref))
            }) {
                return Ok(resolved_from_model(model));
            }
            return Ok(resolved_from_parts(
                provider.to_string(),
                model_ref.to_string(),
                None,
                None,
            ));
        }
    }
    if let Some(found) = catalog
        .aliases
        .iter()
        .find(|entry| entry.model_id == requested)
        .map(|entry| alias_to_resolved(catalog, entry))
    {
        return Ok(found);
    }
    if let Some(model) = catalog.models.iter().find(|entry| entry.id == requested) {
        return Ok(resolved_from_model(model));
    }

    if looks_like_passthrough_id(catalog, requested) {
        Ok(ResolvedModel {
            provider: DEFAULT_PASSTHROUGH_PROVIDER.to_string(),
            model_id: requested.to_string(),
            ..ResolvedModel::default()
        })
    } else if requested.contains('/') || requested.contains(':') {
        // Provider-qualified in shape but unresolvable. Failing here is the
        // point: sending it to the local passthrough provider silently swaps
        // the model the caller named for a local one that is usually not even
        // running, and the resulting connection refusal names Ollama rather
        // than the selector that caused it.
        Err(ResolveError::UnresolvedSelector {
            requested: requested.to_string(),
            leading_segment: selector_leading_segment(requested).map(str::to_string),
        })
    } else {
        Err(ResolveError::UnknownAlias {
            requested: requested.to_string(),
        })
    }
}

/// Admit a local passthrough, refusing one whose `prefix:` is a near miss for
/// a hosted provider unless a local runtime actually lists the model.
/// `installed` is asked only for a near miss, so ordinary selectors never probe
/// a runtime. The passthrough is announced only once it is admitted.
pub(super) fn admit_local_passthrough(
    catalog: &ProviderCatalog,
    requested: &str,
    resolved: &ResolvedModel,
    installed: impl FnOnce() -> Option<bool>,
) -> Result<(), ResolveError> {
    let is_passthrough = resolved.provider == DEFAULT_PASSTHROUGH_PROVIDER
        && resolved.model_id == requested
        && catalog_model_by_provider_id(catalog, &resolved.provider, requested).is_none();
    if !is_passthrough {
        return Ok(());
    }
    let typo = hosted_provider_typo(catalog, requested);
    let Some((provider, suggestion)) = typo.filter(|_| installed() != Some(true)) else {
        eprintln!(
            "burin: model '{requested}' is not in the provider catalog; passing it through to \
             provider '{DEFAULT_PASSTHROUGH_PROVIDER}'."
        );
        return Ok(());
    };
    Err(ResolveError::UnknownProvider {
        requested: requested.to_string(),
        provider: provider.to_string(),
        suggestion: suggestion.to_string(),
    })
}

/// The hosted provider a `prefix:model` selector most likely meant to name.
///
/// Within edit distance 2, or 1 for ids of four characters or fewer, so `phi`
/// and `yi` are not read as typos of `xai`. Local runtimes are never suggested:
/// their model names (`llama3`, `llava`) sit next to `ollama`.
fn hosted_provider_typo<'a, 'c>(
    catalog: &'c ProviderCatalog,
    requested: &'a str,
) -> Option<(&'a str, &'c str)> {
    let (prefix, model) = requested.split_once(':')?;
    if prefix.is_empty() || model.is_empty() || prefix.contains('/') {
        return None;
    }
    let lowered = prefix.to_ascii_lowercase();
    catalog
        .providers
        .iter()
        .filter(|entry| !matches!(entry.classification, ProviderClassification::Local))
        .filter_map(|entry| {
            let distance = strsim::levenshtein(&lowered, &entry.id);
            let limit = if entry.id.chars().count() <= 4 { 1 } else { 2 };
            (distance <= limit).then_some((distance, entry.id.as_str()))
        })
        .min()
        .map(|(_, id)| (prefix, id))
}

/// The provider-position segment of a qualified selector, if it has one.
fn selector_leading_segment(requested: &str) -> Option<&str> {
    requested
        .split_once('/')
        .or_else(|| requested.split_once(':'))
        .map(|(head, _)| head)
}

/// Whether `requested` is a deliberate raw local tag rather than a failed
/// provider-qualified selection.
///
/// Two rules, both fail-closed:
///
/// * A selector whose leading segment names a catalog provider is always a
///   provider-qualified selector. If it did not resolve above it is wrong, not
///   local.
/// * A local Ollama tag carries a `:tag` suffix (`qwen3.6:35b`,
///   `library/qwen3.6:35b`). A bare `vendor/model` is a provider-native id, so
///   treating it as a local tag masks exactly the typo class this guards.
fn looks_like_passthrough_id(catalog: &ProviderCatalog, requested: &str) -> bool {
    let names_provider = selector_leading_segment(requested)
        .is_some_and(|leading| catalog.providers.iter().any(|entry| entry.id == leading));
    !names_provider && requested.contains(':')
}
