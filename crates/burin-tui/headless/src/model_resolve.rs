//! Shared provider-catalog model resolution for headless commands.
//!
//! The implementation lives in `burin-tui-util` so the headless CLI and the
//! interactive `/model` picker share alias resolution and API-key preflight.
//!
//! `burin-tui-util` owns the credential precedence order but cannot open the
//! durable store — the store adapter lives above it. This module binds the
//! default store as that last hop, so headless preflight sees a key stored with
//! `burin headless keys set` instead of reporting it missing (bc#6303).

use burin_tui_host::ProviderCredentialStore;
use burin_tui_util::provider_env::DurableCredentialSource;

pub use burin_tui_util::model_catalog::{resolve_model, ResolveError, ResolvedModel};

/// Run a closure with the default durable credential source bound.
///
/// A store that will not open is not an error: the precedence order then stops
/// after the environment and dotenv steps, exactly as it did before this hop
/// existed.
fn with_durable_source<T>(call: impl FnOnce(Option<&dyn DurableCredentialSource>) -> T) -> T {
    let store = ProviderCredentialStore::default_durable_source();
    call(
        store
            .as_ref()
            .map(|store| store as &dyn DurableCredentialSource),
    )
}

/// Ask the shared policy for a named alternative after an unavailable route.
pub fn unavailable_route_suggestion(
    project_root: &str,
    model: &ResolvedModel,
    automatic: bool,
    local_probe: burin_tui_util::model_catalog::RouteProbe,
) -> Option<burin_tui_util::model_catalog::ReadinessSuggestion> {
    let catalog = burin_tui_util::model_catalog::ProviderCatalog::load_for_project(project_root)?;
    with_durable_source(|durable| {
        catalog
            .route_readiness(project_root, model, automatic, local_probe, durable)
            .suggestion
    })
}

pub fn message_with_suggestion(
    message: &str,
    route: &burin_tui_util::model_catalog::ReadinessSuggestion,
) -> String {
    format!(
        "{message}\nA provider key is available for {}/{}. Choose it with --model '{}:{}'. Hosted requests still require your privacy choice.",
        route.provider, route.model_id, route.provider, route.model_id
    )
}

/// Resolve a selector to the provider route a run would actually use.
pub fn resolve_model_route(
    project_root: &str,
    model: Option<&str>,
) -> Result<ResolvedModel, ResolveError> {
    with_durable_source(|durable| {
        burin_tui_util::model_catalog::resolve_model_route(project_root, model, durable)
    })
}

/// Pre-flight the provider's API key across the full precedence order.
pub fn preflight_provider_key(project_root: &str, provider: &str) -> Result<(), ResolveError> {
    with_durable_source(|durable| {
        burin_tui_util::model_catalog::preflight_provider_key(project_root, provider, durable)
    })
}

/// Pre-flight against a catalog the caller already loaded.
pub fn preflight_provider_key_with_catalog(
    project_root: &str,
    catalog: &burin_tui_util::model_catalog::ProviderCatalog,
    provider: &str,
) -> Result<(), ResolveError> {
    with_durable_source(|durable| {
        burin_tui_util::model_catalog::preflight_provider_key_with_catalog(
            project_root,
            catalog,
            provider,
            durable,
        )
    })
}
