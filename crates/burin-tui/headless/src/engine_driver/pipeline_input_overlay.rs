//! The pipeline-input overlay a headless run hands the engine, and the
//! process-environment guard that supports it.
//!
//! Split out of `engine_driver.rs` to keep that file under the source length
//! cap. Nothing here changed in the move; the items keep their previous
//! visibility and are re-exported to the parent module by name.

use std::collections::BTreeSet;
use std::ffi::OsString;

use anyhow::{anyhow, Context, Result};
use serde_json::{Map, Value};

use burin_tui_host::EscapingLabelPolicy;
use burin_tui_util::session_config;

use super::{bind_prepared_verifier_authority, PreparedVerifierAuthority};

pub(super) struct EnvVarGuard {
    key: &'static str,
    previous: Option<OsString>,
}

impl EnvVarGuard {
    pub(super) fn set(key: &'static str, value: impl AsRef<str>) -> Self {
        let previous = std::env::var_os(key);
        std::env::set_var(key, value.as_ref());
        Self { key, previous }
    }
}

impl Drop for EnvVarGuard {
    fn drop(&mut self) {
        if let Some(previous) = &self.previous {
            std::env::set_var(self.key, previous);
        } else {
            std::env::remove_var(self.key);
        }
    }
}

pub(super) fn pipeline_input_overlay_from_str(raw: &str) -> Result<Map<String, Value>> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(Map::new());
    }
    let value: Value = serde_json::from_str(trimmed)
        .context("BURIN_HEADLESS_PIPELINE_INPUT_JSON must be valid JSON")?;
    value
        .as_object()
        .cloned()
        .ok_or_else(|| anyhow!("BURIN_HEADLESS_PIPELINE_INPUT_JSON must be a JSON object"))
}

pub(super) fn pipeline_input_overlay_from_env() -> Result<Map<String, Value>> {
    let persisted = session_config::pipeline_input_overlay(&session_config::load());
    let env_overlay = match std::env::var("BURIN_HEADLESS_PIPELINE_INPUT_JSON") {
        Ok(raw) => pipeline_input_overlay_from_str(&raw)?,
        Err(_) => Map::new(),
    };
    Ok(session_config::merge_pipeline_input_overlays(
        persisted,
        env_overlay,
    ))
}

/// Provider routes named by reviewer pins and by an explicit smart-escalation
/// target must be declared before Harn prepares the run, or the call is denied
/// network and secret access when it fires. The later pipeline-input merge uses
/// the same precedence order.
pub(super) fn declared_model_call_providers(
    runtime_overlay: &Map<String, Value>,
    project_root: &str,
) -> Result<Vec<String>> {
    let merged = session_config::merge_pipeline_input_overlays(
        pipeline_input_overlay_from_env()?,
        runtime_overlay.clone(),
    );
    let mut providers = BTreeSet::new();
    for (model_key, provider_key) in [
        ("review_verifier_model", "review_verifier_provider"),
        ("smart_model", "smart_provider"),
    ] {
        let Some(model) = merged.get(model_key).and_then(Value::as_str).map(str::trim) else {
            continue;
        };
        if model.is_empty() {
            continue;
        }
        let explicit = merged
            .get(provider_key)
            .and_then(Value::as_str)
            .map(str::trim);
        let provider = if let Some(explicit) = explicit.filter(|name| !name.is_empty()) {
            explicit.to_string()
        } else {
            burin_tui_util::model_catalog::resolve_model(project_root, Some(model))
                .with_context(|| {
                    format!("resolve {model_key} provider before preparing authority")
                })?
                .provider
        };
        providers.insert(provider);
    }
    Ok(providers.into_iter().collect())
}

pub(super) fn pipeline_input_overlay_for_runtime(
    runtime_overlay: Map<String, Value>,
    verifier_authority: Option<&PreparedVerifierAuthority>,
    escaping: EscapingLabelPolicy,
) -> Result<Map<String, Value>> {
    let base = pipeline_input_overlay_from_env()?;
    let mut merged = session_config::merge_pipeline_input_overlays(base, runtime_overlay);
    // Deliver feature flags host-side (bc#4282). Inserted after the merge so the
    // freshly resolved map is authoritative over any persisted/env overlay. In
    // evals `BURIN_FLAGS_FILE` is pinned to an inert cache and
    // `BURIN_FLAGS_LOCAL_FILE` to the per-run snapshot, so this equals the
    // overlay-only active map — no ambient ~/.burin contamination.
    burin_tui_util::feature_flags::inject_feature_flag_variants(&mut merged);
    // The pipelines root, for the same reason and at the same point: a host
    // fact the confined run must not derive for itself (bc#8963).
    burin_tui_util::paths::inject_pipelines_root(&mut merged);
    // The Harn-side steering list reads its strictness from here, so one
    // operator choice governs both gates rather than two that can disagree.
    merged.insert(
        "command_steering_mode".to_string(),
        Value::String(escaping.steering_mode().to_string()),
    );
    if let Some(authority) = verifier_authority {
        bind_prepared_verifier_authority(&mut merged, authority);
    }
    // Last, because it reads the merged verifier and any declaration from
    // either channel. Resolving it earlier resolves it from one channel and
    // then overwrites the other (#9166).
    crate::session_goal_input::resolve_link_requirement_into(&mut merged);
    Ok(merged)
}
