//! The headless projection of Harn's per-call reasoning receipts.
//!
//! Burin owns only what the operator requested. Harn owns resolution and the
//! provider request body, so this module copies Harn's persisted evidence into
//! the product envelope without reconstructing either decision.

use std::path::Path;

use anyhow::{Context, Result};
use serde_json::{json, Map, Value};

use crate::cli::AgentArgs;
use crate::model_resolve::ResolvedModel;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum RequestSource {
    CommandLine,
    SavedConfig,
    ModelDefault,
}

impl RequestSource {
    const fn as_str(self) -> &'static str {
        match self {
            Self::CommandLine => "command_line",
            Self::SavedConfig => "saved_config",
            Self::ModelDefault => "model_default",
        }
    }
}

/// The requested half of the receipt, resolved once at the headless boundary.
#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) struct ReasoningEffortRequest {
    level: Option<String>,
    source: RequestSource,
}

impl ReasoningEffortRequest {
    pub(super) fn resolve(args: &AgentArgs, resolved: &ResolvedModel) -> Self {
        if let Some(level) = args.effort {
            return Self {
                level: Some(level.as_str().to_string()),
                source: RequestSource::CommandLine,
            };
        }
        if let Some(level) = burin_tui_util::model_selection_config::persisted_reasoning_effort(
            &resolved.provider,
            &resolved.model_id,
        ) {
            return Self {
                level: Some(level),
                source: RequestSource::SavedConfig,
            };
        }
        Self {
            level: None,
            source: RequestSource::ModelDefault,
        }
    }

    pub(super) fn insert_into_pipeline_input(
        &self,
        mut overlay: Map<String, Value>,
    ) -> Map<String, Value> {
        if let Some(level) = self.level.as_ref() {
            overlay.insert(
                "selected_reasoning_effort".to_string(),
                Value::String(level.clone()),
            );
        }
        overlay
    }

    pub(super) fn attach_request(&self, envelope: &mut Value) {
        let Some(object) = envelope.as_object_mut() else {
            return;
        };
        object.insert(
            "reasoning_effort".to_string(),
            json!({
                "schema": "burin.reasoning_effort_receipt.v1",
                "requested": {
                    "source": self.source.as_str(),
                    "level": self.level,
                },
                // Filled from the Harn-authored run record after it is
                // materialized. Null is intentionally not an empty census.
                "calls": Value::Null,
                "gaps": [],
            }),
        );
    }
}

/// Complete a request already attached to `envelope` from Harn's run record.
///
/// A missing `reasoning_receipts` field stays null. It means the producer did
/// not report, which must never read as an agreeing call or as a measured zero.
pub(super) fn complete_from_run_record(envelope: &mut Value, path: &Path) -> Result<()> {
    let Some(receipt) = envelope
        .get_mut("reasoning_effort")
        .and_then(Value::as_object_mut)
    else {
        return Ok(());
    };
    let record: Value = serde_json::from_slice(
        &std::fs::read(path).with_context(|| format!("read Harn run record {}", path.display()))?,
    )
    .with_context(|| format!("decode Harn run record {}", path.display()))?;
    let calls = record
        .pointer("/evidence/reasoning_receipts")
        .cloned()
        .unwrap_or(Value::Null);
    anyhow::ensure!(
        calls.is_null() || calls.is_array(),
        "Harn run record reasoning receipts must be null or an array"
    );
    let gaps = record
        .pointer("/evidence/gaps")
        .and_then(Value::as_array)
        .map(|items| {
            items
                .iter()
                .filter(|gap| {
                    gap.get("component").and_then(Value::as_str) == Some("reasoning_receipts")
                })
                .cloned()
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();
    receipt.insert("calls".to_string(), calls);
    receipt.insert("gaps".to_string(), Value::Array(gaps));
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn request(level: Option<&str>, source: RequestSource) -> ReasoningEffortRequest {
        ReasoningEffortRequest {
            level: level.map(str::to_string),
            source,
        }
    }

    fn project(record: Value, requested: ReasoningEffortRequest) -> Value {
        let root = tempfile::tempdir().expect("tempdir");
        let path = root.path().join("run.json");
        std::fs::write(&path, serde_json::to_vec(&record).expect("encode record"))
            .expect("write record");
        let mut envelope = json!({});
        requested.attach_request(&mut envelope);
        complete_from_run_record(&mut envelope, &path).expect("project receipt");
        envelope["reasoning_effort"].clone()
    }

    /// Falsifier: the provider carried a different rung than the command line
    /// requested. The headless envelope must expose both facts verbatim.
    #[test]
    fn a_lowered_rung_is_visible_from_the_product_envelope() {
        let receipt = project(
            json!({
                "evidence": {
                    "reasoning_receipts": [{
                        "index": 0,
                        "provider": "gemini",
                        "model": "gemini-3.6-pro",
                        "wire_dialect": "gemini_interactions",
                        "resolved_mode": "effort",
                        "resolved_level": "xhigh",
                        "resolved_budget_tokens": null,
                        "sent_status": "carried",
                        "sent_field": "generation_config.thinking_level",
                        "sent_value": "high",
                        "candidate_fields": ["generation_config.thinking_level"]
                    }],
                    "gaps": []
                }
            }),
            request(Some("xhigh"), RequestSource::CommandLine),
        );

        assert_eq!(receipt["requested"]["level"], "xhigh");
        assert_eq!(receipt["calls"][0]["resolved_level"], "xhigh");
        assert_eq!(receipt["calls"][0]["sent_value"], "high");
    }

    #[test]
    fn no_explicit_effort_names_the_default_source_and_harns_resolved_default() {
        let receipt = project(
            json!({
                "evidence": {
                    "reasoning_receipts": [{
                        "index": 0,
                        "resolved_mode": "effort",
                        "resolved_level": "medium",
                        "sent_status": "carried",
                        "sent_value": "medium"
                    }],
                    "gaps": []
                }
            }),
            request(None, RequestSource::ModelDefault),
        );

        assert_eq!(receipt["requested"]["source"], "model_default");
        assert!(receipt["requested"]["level"].is_null());
        assert_eq!(receipt["calls"][0]["resolved_level"], "medium");
    }

    #[test]
    fn an_old_run_record_does_not_read_as_an_empty_or_agreeing_census() {
        let receipt = project(
            json!({"evidence": {"gaps": []}}),
            request(Some("xhigh"), RequestSource::CommandLine),
        );

        assert!(receipt["calls"].is_null());
        assert_ne!(receipt["calls"], json!([]));
    }

    #[test]
    fn a_truncated_harn_census_projects_its_gap_beside_the_calls() {
        let receipt = project(
            json!({
                "evidence": {
                    "reasoning_receipts": [],
                    "gaps": [{
                        "component": "reasoning_receipts",
                        "code": "receipt_limit_exceeded",
                        "message": "one receipt was not retained"
                    }, {
                        "component": "flight_recording",
                        "code": "write_failed"
                    }]
                }
            }),
            request(None, RequestSource::ModelDefault),
        );

        assert_eq!(receipt["gaps"].as_array().map(Vec::len), Some(1));
        assert_eq!(receipt["gaps"][0]["code"], "receipt_limit_exceeded");
    }
}
