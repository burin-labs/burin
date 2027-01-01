//! Pure projection of Harn catalog entries into model-picker rows.

use std::collections::{HashMap, HashSet};

use crate::format::compact_count;

use super::{
    CatalogAlias, CatalogModel, CatalogProvider, CatalogVariant, ModelAvailabilityStatus,
    ModelPickerAvailability, ModelPickerEntry, PickerHostReadiness, ProviderCatalog,
    ProviderClassification,
};

pub(super) fn entries(
    catalog: &ProviderCatalog,
    readiness: &PickerHostReadiness,
    current_route: Option<&str>,
) -> Vec<ModelPickerEntry> {
    let providers: HashMap<&str, &CatalogProvider> = catalog
        .providers
        .iter()
        .map(|provider| (provider.id.as_str(), provider))
        .collect();
    let models: HashMap<(&str, &str), &CatalogModel> = catalog
        .models
        .iter()
        .map(|model| ((model.provider.as_str(), model.id.as_str()), model))
        .collect();
    let mut seen = HashSet::new();
    let mut rows = HashMap::new();
    let mut entries = Vec::new();

    for variant in catalog
        .variants
        .iter()
        .filter(|variant| !variant.id.trim().is_empty())
    {
        if !seen.insert(variant.id.clone()) {
            continue;
        }
        let provider = providers.get(variant.provider.as_str()).copied();
        let model = models
            .get(&(variant.provider.as_str(), variant.model_id.as_str()))
            .copied();
        entries.push(build_entry(
            EntryDraft {
                selector: variant.id.clone(),
                label: variant.label.clone(),
                base_detail: variant_picker_detail(variant, provider, model),
                provider_id: &variant.provider,
                model_id: &variant.model_id,
                provider,
                model,
                is_preset: true,
                extra_keywords: &[variant.id.as_str(), variant.label.as_str()],
            },
            readiness,
        ));
    }

    for alias in catalog
        .aliases
        .iter()
        .filter(|alias| !alias.name.trim().is_empty())
    {
        if !seen.insert(alias.name.clone()) {
            continue;
        }
        // One row per provider and model; further names only help to find it.
        let row = (alias.provider.as_str(), alias.model_id.as_str());
        if let Some(&index) = rows.get(&row) {
            let entry: &mut ModelPickerEntry = &mut entries[index];
            entry.aliases.push(alias.name.clone());
            entry.keywords.push(' ');
            entry.keywords.push_str(&alias.name);
            continue;
        }
        rows.insert(row, entries.len());
        let provider = providers.get(alias.provider.as_str()).copied();
        let model = models
            .get(&(alias.provider.as_str(), alias.model_id.as_str()))
            .copied();
        let label = model
            .and_then(|model| {
                [model.display_name.as_str(), model.name.as_str()]
                    .into_iter()
                    .find(|name| !name.trim().is_empty())
            })
            .unwrap_or(alias.name.as_str())
            .to_string();
        entries.push(build_entry(
            EntryDraft {
                selector: alias.name.clone(),
                label,
                base_detail: picker_detail(alias, provider, model),
                provider_id: &alias.provider,
                model_id: &alias.model_id,
                provider,
                model,
                is_preset: false,
                extra_keywords: &[alias.name.as_str()],
            },
            readiness,
        ));
    }

    // A retired model cannot be chosen. Only the one in use stays, marked.
    entries.retain_mut(|entry| {
        let chosen = super::resolve_from_catalog(catalog, &entry.served_route);
        if !matches!(chosen, Err(super::ResolveError::RetiredModel { .. })) {
            return true;
        }
        entry.badge = crate::localization::translate("retired").to_string();
        current_route == Some(entry.served_route.as_str())
    });

    entries.sort_by(|left, right| {
        left.availability
            .cmp(&right.availability)
            .then_with(|| {
                left.provider_display
                    .to_ascii_lowercase()
                    .cmp(&right.provider_display.to_ascii_lowercase())
            })
            .then_with(|| {
                left.label
                    .to_ascii_lowercase()
                    .cmp(&right.label.to_ascii_lowercase())
            })
            .then_with(|| left.selector.cmp(&right.selector))
    });
    entries
}

struct EntryDraft<'a> {
    selector: String,
    label: String,
    base_detail: String,
    provider_id: &'a str,
    model_id: &'a str,
    provider: Option<&'a CatalogProvider>,
    model: Option<&'a CatalogModel>,
    is_preset: bool,
    extra_keywords: &'a [&'a str],
}

fn build_entry(draft: EntryDraft<'_>, readiness: &PickerHostReadiness) -> ModelPickerEntry {
    let provider_display = provider_display_name(draft.provider, draft.provider_id);
    let (availability, unavailable_reason) =
        classify_availability(draft.provider_id, draft.provider, readiness);
    let reasoning_label = draft.model.and_then(reasoning_summary);
    let logical_model = draft.model.and_then(|model| model.logical_model.clone());
    let served_route = format!("{}:{}", draft.provider_id, draft.model_id);
    let badge = availability.badge_label().to_string();
    let mut detail_parts = Vec::new();
    detail_parts.push(provider_display.clone());
    if let Some(reasoning) = reasoning_label.as_ref() {
        detail_parts.push(reasoning.clone());
    }
    if let Some(reason) = unavailable_reason.as_ref() {
        detail_parts.push(reason.clone());
    }
    if !draft.base_detail.is_empty() {
        // Keep compact catalog facts after the semantic fields.
        detail_parts.push(draft.base_detail);
    }
    if let Some(logical) = logical_model.as_ref() {
        if logical != &draft.label && !served_route.ends_with(logical.as_str()) {
            detail_parts.push(format!("logical {logical}"));
        }
    }
    let detail = crate::metadata_line::join_metadata(&detail_parts);
    let keywords = search_keywords(SearchKeywordInput {
        label: &draft.label,
        selector: &draft.selector,
        provider_id: draft.provider_id,
        provider_display: &provider_display,
        model: draft.model,
        availability,
        served_route: &served_route,
        logical_model: logical_model.as_deref(),
        extra_keywords: draft.extra_keywords,
    });

    ModelPickerEntry {
        aliases: if draft.is_preset {
            Vec::new()
        } else {
            vec![draft.selector.clone()]
        },
        selector: draft.selector,
        label: draft.label,
        detail,
        badge,
        provider_id: draft.provider_id.to_string(),
        provider_display,
        is_preset: draft.is_preset,
        availability,
        unavailable_reason,
        keywords,
        logical_model,
        served_route,
        reasoning_label,
    }
}

fn classify_availability(
    provider_id: &str,
    provider: Option<&CatalogProvider>,
    readiness: &PickerHostReadiness,
) -> (ModelPickerAvailability, Option<String>) {
    let configured = readiness.configured_providers.contains(provider_id);
    let is_local = provider
        .is_some_and(|provider| matches!(provider.classification, ProviderClassification::Local));
    let auth_required = provider
        .map(|provider| &provider.auth)
        .map(|auth| auth.required)
        .unwrap_or(false);
    let missing_env = provider
        .map(|provider| &provider.auth)
        .map(|auth| auth.env.as_slice())
        .unwrap_or(&[])
        .join("/");

    if configured {
        if is_local {
            return (ModelPickerAvailability::LocalInstalled, None);
        }
        return (ModelPickerAvailability::ConfiguredHosted, None);
    }

    let reason = if is_local {
        Some("local runtime not ready".to_string())
    } else if auth_required && !missing_env.is_empty() {
        Some(format!("needs {missing_env}"))
    } else if auth_required {
        Some("needs provider credential".to_string())
    } else {
        Some("unavailable".to_string())
    };
    (ModelPickerAvailability::Unavailable, reason)
}

/// Human-facing provider name: the catalog display name when present, else the
/// bare provider id.
fn provider_display_name(provider: Option<&CatalogProvider>, provider_id: &str) -> String {
    provider
        .map(|provider| provider.display_name.as_str())
        .filter(|name| !name.trim().is_empty())
        .unwrap_or(provider_id)
        .to_string()
}

fn picker_detail(
    alias: &CatalogAlias,
    provider: Option<&CatalogProvider>,
    model: Option<&CatalogModel>,
) -> String {
    picker_model_detail(
        &alias.name,
        &alias.provider,
        &alias.model_id,
        provider,
        model,
    )
}

fn variant_picker_detail(
    variant: &CatalogVariant,
    provider: Option<&CatalogProvider>,
    model: Option<&CatalogModel>,
) -> String {
    let mut parts = Vec::new();
    let description = variant.description.trim();
    if !description.is_empty() {
        parts.push(description.to_string());
    }
    parts.push(picker_model_detail(
        &variant.label,
        &variant.provider,
        &variant.model_id,
        provider,
        model,
    ));
    crate::metadata_line::join_metadata(&parts)
}

fn picker_model_detail(
    label: &str,
    provider_id: &str,
    model_id: &str,
    provider: Option<&CatalogProvider>,
    model: Option<&CatalogModel>,
) -> String {
    let provider_name = provider
        .map(|provider| provider.display_name.as_str())
        .unwrap_or(provider_id);
    let model_name = model.map(|model| model.name.as_str()).unwrap_or(model_id);
    let mut parts = Vec::new();
    if model_name != label {
        parts.push(model_name.to_string());
    }
    // Provider is shown as its own semantic field on the row; keep it out of
    // the trailing fact strip to avoid compressing identity into one blob.
    let _ = provider_name;
    if let Some(context) = model.and_then(effective_context_window_for_model) {
        let label = if model
            .and_then(|model| model.runtime_context_window)
            .is_some()
        {
            "runtime ctx"
        } else {
            "ctx"
        };
        parts.push(format!("{} {label}", compact_count(context)));
    }
    if let Some(performance) = model.and_then(|model| model.performance.as_ref()) {
        if let Some(tokens_per_sec) = performance.output_tokens_per_sec {
            parts.push(format!("{}/s", compact_decimal(tokens_per_sec)));
        }
        if let Some(ttft_ms) = performance.observed_ttft_ms {
            parts.push(format!("{} TTFT", compact_duration_ms(ttft_ms as f64)));
        } else if let Some(answer_s) = performance.time_to_answer_s {
            parts.push(format!("{} answer", compact_duration_s(answer_s)));
        }
    }
    if let Some(tier) = model.map(|model| model.tier.as_str()) {
        parts.push(tier.to_string());
    }
    if let Some(model) = model {
        parts.extend(display_capabilities(model));
        match model.availability {
            ModelAvailabilityStatus::Serverless => parts.push("serverless".to_string()),
            ModelAvailabilityStatus::Dedicated => parts.push("dedicated".to_string()),
            ModelAvailabilityStatus::Unknown => {}
        }
    }
    if let Some(pricing) = model.and_then(|model| model.pricing.as_ref()) {
        parts.push(format!(
            "${}/${} MTok",
            compact_price(pricing.input_per_mtok),
            compact_price(pricing.output_per_mtok)
        ));
    }
    crate::metadata_line::join_metadata(&parts)
}

fn reasoning_summary(model: &CatalogModel) -> Option<String> {
    let levels = &model.reasoning.effort_levels;
    if levels.is_empty() {
        return None;
    }
    Some(format!("effort {}", levels.join("/")))
}

struct SearchKeywordInput<'a> {
    label: &'a str,
    selector: &'a str,
    provider_id: &'a str,
    provider_display: &'a str,
    model: Option<&'a CatalogModel>,
    availability: ModelPickerAvailability,
    served_route: &'a str,
    logical_model: Option<&'a str>,
    extra_keywords: &'a [&'a str],
}

fn search_keywords(input: SearchKeywordInput<'_>) -> String {
    let mut parts = vec![
        input.label.to_string(),
        input.selector.to_string(),
        input.provider_id.to_string(),
        input.provider_display.to_string(),
        input.served_route.to_string(),
        input.availability.badge_label().to_string(),
        input.availability.header_label().to_string(),
        tokenize_for_search(input.label),
        tokenize_for_search(input.selector),
    ];
    if let Some(model) = input.model {
        for name in [&model.name, &model.display_name] {
            parts.push(name.to_string());
            parts.push(tokenize_for_search(name));
        }
        parts.push(model.id.clone());
        parts.push(tokenize_for_search(&model.id));
        parts.extend(model.capability_tags.iter().cloned());
    }
    if let Some(logical) = input.logical_model {
        parts.push(logical.to_string());
        parts.push(tokenize_for_search(logical));
    }
    for extra in input.extra_keywords {
        parts.push((*extra).to_string());
        parts.push(tokenize_for_search(extra));
    }
    parts.join(" ")
}

fn tokenize_for_search(value: &str) -> String {
    value
        .chars()
        .map(|ch| match ch {
            '-' | '_' | '/' | ':' | '.' => ' ',
            _ => ch,
        })
        .collect::<String>()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn display_capabilities(model: &CatalogModel) -> Vec<String> {
    const ORDERED: &[&str] = &[
        "tools",
        "vision",
        "thinking",
        "extended_thinking",
        "adaptive_thinking",
        "prompt_caching",
        "tool_search",
    ];
    let tags: HashSet<&str> = model.capability_tags.iter().map(String::as_str).collect();
    ORDERED
        .iter()
        .filter(|tag| tags.contains(**tag))
        .take(3)
        .map(|tag| tag.replace('_', " "))
        .collect()
}

fn effective_context_window_for_model(model: &CatalogModel) -> Option<u64> {
    Some(model.runtime_context_window.unwrap_or(model.context_window))
}

fn compact_price(value: f64) -> String {
    let formatted = format!("{value:.2}");
    formatted
        .trim_end_matches('0')
        .trim_end_matches('.')
        .to_string()
}

fn compact_decimal(value: f64) -> String {
    if value >= 100.0 {
        format!("{value:.0}")
    } else if value >= 10.0 {
        format!("{value:.1}")
            .trim_end_matches('0')
            .trim_end_matches('.')
            .to_string()
    } else {
        compact_price(value)
    }
}

fn compact_duration_ms(value: f64) -> String {
    if value >= 1_000.0 {
        compact_duration_s(value / 1_000.0)
    } else {
        format!("{}ms", compact_decimal(value))
    }
}

fn compact_duration_s(value: f64) -> String {
    format!("{}s", compact_decimal(value))
}
