//! One model-window lookup shared by `/context` and the persistent header.
//!
//! Harn owns the per-request token count. The selected model and catalog own
//! capacity; cumulative billed usage is never a substitute for either fact.

use burin_tui_host::SelectedModel;
use burin_tui_state::ContextTokenBreakdown;
use burin_tui_util::format::compact_count;
use burin_tui_util::model_catalog::{resolve_from_catalog, ProviderCatalog};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ContextHeadroom {
    pub used_tokens: u64,
    pub limit_tokens: Option<u64>,
}

impl ContextHeadroom {
    /// Plain status text for the screen-reader layout, including the reply reserve.
    pub(crate) fn accessible_status(self) -> String {
        let used = compact_count(self.used_tokens);
        match self.limit_tokens {
            Some(limit) if self.used_tokens <= limit => format!(
                "Latest context: {used} used, {} left (reply reserved).",
                compact_count(limit - self.used_tokens)
            ),
            Some(limit) => format!(
                "Latest context: {used} used, {} over limit (reply reserved).",
                compact_count(self.used_tokens - limit)
            ),
            None => format!("Latest context: {used} used, limit unknown (reply reserved)."),
        }
    }
}

pub(crate) fn context_limit_tokens(
    project_root: &str,
    selected: &SelectedModel,
    breakdown: &ContextTokenBreakdown,
) -> Option<u64> {
    if selected.provider == breakdown.provider && selected.model == breakdown.model {
        if let Some(window) = selected
            .context_window
            .and_then(|window| u64::try_from(window).ok())
            .filter(|window| *window > 0)
        {
            return Some(window);
        }
    }
    if breakdown.provider.is_empty() || breakdown.model.is_empty() {
        return None;
    }
    let catalog = ProviderCatalog::load_for_project(project_root)?;
    let resolved = resolve_from_catalog(
        &catalog,
        &format!("{}:{}", breakdown.provider, breakdown.model),
    )
    .ok()?;
    resolved
        .effective_context_window()
        .and_then(|window| u64::try_from(window).ok())
        .filter(|window| *window > 0)
}

/// A model switch cannot keep showing the previous model's measurement.
/// An empty selection means auto-routing, so the checkpoint names the model.
pub(crate) fn current_context_headroom(
    project_root: &str,
    selected: &SelectedModel,
    breakdown: Option<&ContextTokenBreakdown>,
) -> Option<ContextHeadroom> {
    let breakdown = breakdown?;
    if (!selected.provider.is_empty() && selected.provider != breakdown.provider)
        || (!selected.model.is_empty() && selected.model != breakdown.model)
    {
        return None;
    }
    Some(ContextHeadroom {
        used_tokens: breakdown.context_tokens,
        limit_tokens: context_limit_tokens(project_root, selected, breakdown),
    })
}
