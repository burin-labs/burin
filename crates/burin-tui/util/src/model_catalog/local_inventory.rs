use std::collections::BTreeMap;

use burin_host_core::{ProviderInventory, ProviderInventoryEntry};

/// Local runtime facts, not model preference. Missing providers are unmeasured.
/// Membership and normalization belong to `burin_host_core`, the policy owner
/// the IDE shares; this type only carries what each runtime reported.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct LocalModelInventory(BTreeMap<String, Vec<String>>);

impl LocalModelInventory {
    /// Read each catalog local runtime through the same bounded model reader
    /// used by preflight. Failed probes remain unmeasured, not empty successes.
    pub fn probe(project_root: &str, catalog: &super::ProviderCatalog) -> Self {
        Self::new(
            catalog
                .providers
                .iter()
                .filter(|provider| {
                    matches!(
                        provider.classification,
                        super::ProviderClassification::Local
                    )
                })
                .filter_map(|provider| {
                    crate::local_llama_server::installed_models(project_root, catalog, &provider.id)
                        .ok()
                        .map(|models| (provider.id.clone(), models))
                })
                .collect(),
        )
    }

    /// A blank id names no model, so it is dropped here instead of failing the
    /// whole measurement at the policy owner's boundary.
    pub fn new(installed: BTreeMap<String, Vec<String>>) -> Self {
        Self(
            installed
                .into_iter()
                .map(|(provider, models)| {
                    let models = models
                        .into_iter()
                        .filter(|model| !model.trim().is_empty())
                        .collect();
                    (provider, models)
                })
                .collect(),
        )
    }

    pub(crate) fn entries(&self) -> Vec<ProviderInventoryEntry> {
        self.0
            .iter()
            .map(|(provider, models)| ProviderInventoryEntry {
                provider: provider.clone(),
                inventory: ProviderInventory::Measured {
                    model_ids: models.clone(),
                },
            })
            .collect()
    }
}
