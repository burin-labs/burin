//! Shared route usability policy over observed host facts and catalog defaults.

use harn_provider_catalog::ProviderClassification;

use crate::{HostCoreCatalog, ModelRoute};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RouteProbe {
    Unknown,
    Available,
    Unavailable,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RouteFacts {
    pub provider: String,
    pub model_id: String,
    pub automatic: bool,
    pub local_probe: RouteProbe,
    pub keyed_providers: Vec<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RouteReadinessState {
    Ready,
    Unknown,
    Unavailable,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RouteReadiness {
    pub state: RouteReadinessState,
    pub suggestion: Option<ModelRoute>,
}

impl HostCoreCatalog {
    /// Suggest a named catalog default only when an automatic choice is
    /// unavailable. Applying it is the person's choice.
    pub fn route_readiness(&self, facts: RouteFacts) -> RouteReadiness {
        let provider_id = facts.provider.trim().to_ascii_lowercase();
        let selected = self.catalog.providers.iter().find(|p| p.id == provider_id);
        let state = match selected {
            Some(provider) if matches!(provider.classification, ProviderClassification::Local) => {
                match facts.local_probe {
                    RouteProbe::Available => RouteReadinessState::Ready,
                    RouteProbe::Unknown => RouteReadinessState::Unknown,
                    RouteProbe::Unavailable => RouteReadinessState::Unavailable,
                }
            }
            Some(_)
                if facts
                    .keyed_providers
                    .iter()
                    .any(|keyed| keyed.trim().eq_ignore_ascii_case(&provider_id)) =>
            {
                RouteReadinessState::Ready
            }
            Some(_) | None => RouteReadinessState::Unavailable,
        };
        let suggestion =
            if facts.automatic && state == RouteReadinessState::Unavailable && selected.is_some() {
                let mut keys: Vec<_> = facts
                    .keyed_providers
                    .iter()
                    .map(|key| key.trim().to_ascii_lowercase())
                    .collect();
                keys.sort();
                keys.dedup();
                keys.into_iter().find_map(|id| {
                    self.catalog
                        .providers
                        .iter()
                        .find(|p| {
                            p.id == id && matches!(p.classification, ProviderClassification::Hosted)
                        })
                        .and_then(|_| self.default_model_for_provider(&id))
                })
            } else {
                None
            };
        RouteReadiness { state, suggestion }
    }
}
