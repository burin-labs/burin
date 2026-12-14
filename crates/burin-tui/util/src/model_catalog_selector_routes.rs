//! The generated selector projection: every selector the catalog declares,
//! resolved by the resolver that owns the grammar.
//!
//! # Why this artifact exists
//!
//! Two surfaces need to know which route a selector names. The Rust resolver in
//! `model_catalog_selector.rs` owns the grammar; the eval harness's
//! `scripts/lib/model-catalog.harn` used to answer the same question with a
//! second hand-written grammar over the same catalog file. Both sides read the
//! right artifact and disagreed about what it said, on 103 of 1432 declared
//! selectors — retired models the resolver refuses and the harness accepted,
//! every catalog variant id, and the local passthrough form.
//!
//! So the harness stops implementing the grammar and reads its answers. This
//! module enumerates the declared selectors and records what
//! [`resolve_from_catalog`] says about each one, including its refusal of a
//! retired model. Nothing here decides anything: every route in the projection
//! comes back from the resolver, so the projection cannot express a rule the
//! resolver does not have.
//!
//! Undeclared selectors — a provider-qualified reference to a model the catalog
//! does not list, or a raw local tag — stay structural on both sides. Those
//! rules are few and the parity test drives a corpus of them through both.

use std::collections::BTreeSet;

use serde::{Deserialize, Serialize};

use super::model_catalog_selector::resolve_from_catalog_allowing_retired;
use super::*;

/// Schema tag carried in the artifact so a reader can refuse an unknown shape.
pub const SELECTOR_ROUTES_SCHEMA: &str = "burin.selector_routes.v1";

/// Repo-relative path of the generated projection.
///
/// It sits beside the bundled resources rather than inside `provider-catalog/`
/// because that directory is claimed whole by the catalog generator, and an
/// artifact may belong to exactly one generator group.
pub const SELECTOR_ROUTES_REL: &str = "Sources/BurinCore/Resources/selector-routes.generated.json";

/// One declared selector and the route it names.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SelectorRoute {
    /// The selector as the catalog declares it.
    pub selector: String,
    /// Provider id the resolver returns.
    pub provider: String,
    /// Provider-native model id the resolver returns.
    pub model_id: String,
    /// `"ok"`, or `"retired"` when the resolver refuses this selector for a new
    /// run. A retired row keeps its route so historical reads can still map a
    /// recorded id back to its catalog row.
    pub status: String,
    /// Successor the catalog names for a retired selector, when it names one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub superseded_by: Option<String>,
}

/// The generated projection document.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SelectorRoutes {
    pub schema: String,
    /// Selector rows, ordered by selector so the artifact is stable.
    pub routes: Vec<SelectorRoute>,
}

/// Every selector the catalog declares, in stable order.
///
/// Declared means the catalog names it: a variant id, an alias name, an alias
/// target id, a model id, a model's own alias, and the `provider/name`
/// spelling of each of those. The slash forms are enumerated because resolving
/// one is a *lookup*, not a rewrite: `provider/some-alias` comes back as the
/// model's canonical id, so a reader that split the string itself would keep
/// the alias and name a route the resolver never returns.
///
/// The `provider:model` spelling is deliberately absent. That arm is verbatim —
/// the pair it yields is the pair in the string — so a reader reproduces it
/// structurally without knowing anything the catalog has to tell it.
fn declared_selectors(catalog: &ProviderCatalog) -> Vec<String> {
    let mut selectors: BTreeSet<String> = BTreeSet::new();
    let mut insert = |value: String| {
        let value = value.trim().to_string();
        if !value.is_empty() {
            selectors.insert(value);
        }
    };
    for variant in &catalog.variants {
        insert(variant.id.clone());
    }
    for alias in &catalog.aliases {
        insert(alias.name.clone());
        insert(alias.model_id.clone());
        insert(format!("{}/{}", alias.provider, alias.name));
    }
    for model in &catalog.models {
        insert(model.id.clone());
        insert(format!("{}/{}", model.provider, model.id));
        for alias in &model.aliases {
            insert(alias.clone());
            insert(format!("{}/{}", model.provider, alias));
        }
    }
    selectors.into_iter().collect()
}

/// Build the projection from `catalog` by asking the resolver about each
/// declared selector.
///
/// A selector that resolves to nothing is omitted rather than recorded as
/// empty: the artifact says what the catalog declares and the resolver accepts,
/// and a reader treats a missing row as "not declared", which is the same
/// answer the resolver gives.
pub fn build_selector_routes(catalog: &ProviderCatalog) -> SelectorRoutes {
    let mut routes = Vec::new();
    for selector in declared_selectors(catalog) {
        let row = match resolve_from_catalog(catalog, &selector) {
            Ok(resolved) => Some(SelectorRoute {
                selector: selector.clone(),
                provider: resolved.provider,
                model_id: resolved.model_id,
                status: "ok".to_string(),
                superseded_by: None,
            }),
            Err(ResolveError::RetiredModel { superseded_by, .. }) => {
                // The route still has to come from the resolver, not from a
                // second lookup written here: the retired arm is the same
                // resolution with the retirement gate lifted.
                resolve_from_catalog_allowing_retired(catalog, &selector)
                    .ok()
                    .map(|resolved| SelectorRoute {
                        selector: selector.clone(),
                        provider: resolved.provider,
                        model_id: resolved.model_id,
                        status: "retired".to_string(),
                        superseded_by,
                    })
            }
            Err(_) => None,
        };
        if let Some(row) = row {
            routes.push(row);
        }
    }
    SelectorRoutes {
        schema: SELECTOR_ROUTES_SCHEMA.to_string(),
        routes,
    }
}

/// Render the projection as the committed artifact's exact bytes.
pub fn render_selector_routes(catalog: &ProviderCatalog) -> String {
    let mut rendered = serde_json::to_string_pretty(&build_selector_routes(catalog))
        .expect("selector routes serialize");
    rendered.push('\n');
    rendered
}

#[cfg(test)]
#[path = "model_catalog_selector_routes_tests.rs"]
mod model_catalog_selector_routes_tests;
