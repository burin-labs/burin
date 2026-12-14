//! The one owner of every provider catalog a test invents.
//!
//! Harn owns the catalog schema and every record type is
//! `deny_unknown_fields` with almost no `serde(default)`, so a hand-rolled
//! `{"models": [...]}` literal does not decode. It does not fail loudly
//! either: the loader falls back to the shipped catalog or reports the
//! fixture as missing, and the test then asserts against real records or a
//! not-found error. Absence read as success. Every fixture catalog in this
//! repository is therefore derived here, from the shipped records, so a
//! decoder tightening upstream breaks the builder once instead of silently
//! rerouting an arbitrary number of tests.
//!
//! One document, three ways to reach it: [`fixture_catalog`] for a decoded
//! `ProviderCatalog` in memory, [`fixture_catalog_json`] for its JSON text,
//! and [`write_fixture_catalog`] for the tests that need a
//! `provider-catalog.json` on disk.

use std::path::Path;

use super::*;
use serde_json::json;

/// The complete canonical document the facts in `source` imply, as JSON text.
///
/// `source` is a partial catalog: name only what the test varies. Everything
/// else is filled from the shipped catalog's first provider and first model,
/// so the result satisfies the upstream decoder.
///
/// # Panics
/// If `source` is not valid JSON, or the shipped catalog cannot be read.
pub fn fixture_catalog_json(source: &str) -> String {
    fixture_catalog_document(source)
        .expect("fixture catalog document")
        .to_string()
}

/// Write a derived catalog to `path`, creating parent directories.
///
/// This is the seam every on-disk fixture uses. Writing the JSON by hand is
/// what bc#8101 was.
///
/// # Panics
/// If the document cannot be built or the file cannot be written.
pub fn write_fixture_catalog(path: &Path, source: &str) {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).expect("fixture catalog directory");
    }
    std::fs::write(path, fixture_catalog_json(source)).expect("write fixture catalog");
}

/// Construct valid canonical records around the facts a test varies.
pub fn fixture_catalog(source: &str) -> serde_json::Result<ProviderCatalog> {
    serde_json::from_value(fixture_catalog_document(source)?)
}

fn fixture_catalog_document(source: &str) -> serde_json::Result<serde_json::Value> {
    use serde_json::Value;
    fn merge(base: &mut Value, overlay: Value) {
        match (base, overlay) {
            (Value::Object(base), Value::Object(overlay)) => {
                for (key, value) in overlay {
                    merge(base.entry(key).or_insert(Value::Null), value);
                }
            }
            (base, overlay) => *base = overlay,
        }
    }
    let shipped: Value = serde_json::from_str(include_str!(
        "../../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"
    ))?;
    let mut document = shipped.clone();
    for collection in [
        "providers",
        "models",
        "aliases",
        "variants",
        "families",
        "routing_routes",
    ] {
        document[collection] = json!([]);
    }
    document["qc_defaults"] = json!({});
    merge(&mut document, serde_json::from_str(source)?);
    let mut provider = shipped["providers"][0].clone();
    merge(
        &mut provider,
        json!({
            "display_name": "", "classification": "hosted",
            "endpoint": {"base_url": "", "base_url_env": null},
            "auth": {"style": "none", "required": false, "env": []}, "local_runtime": null
        }),
    );
    let mut model = shipped["models"][0].clone();
    merge(
        &mut model,
        json!({
            "name": "", "display_name": "", "aliases": [], "context_window": 0,
            "runtime_context_window": null, "logical_model": null, "served_variant": null,
            "tool_support": {"native": false, "text": false, "preferred_format": null, "parity": null},
            "reasoning": {"effort_levels": []}, "pricing": null, "performance": null,
            "deprecation": {"status": "active", "note": null, "superseded_by": null},
            "availability": "unknown", "capability_tags": [], "tier": ""
        }),
    );
    for (collection, defaults) in [
        ("providers", provider),
        ("models", model),
        (
            "variants",
            json!({"label": "", "description": "Fixture route.", "source": "fixture"}),
        ),
        (
            "families",
            json!({"label": "", "plain_description": "Fixture family.",
                   "dimensions": [], "presets": []}),
        ),
    ] {
        for record in document[collection].as_array_mut().expect("fixture array") {
            let mut complete = defaults.clone();
            merge(&mut complete, record.take());
            for key in ["display_name", "label"] {
                if complete.get(key).and_then(Value::as_str) == Some("") {
                    complete[key] = complete.get("name").unwrap_or(&complete["id"]).clone();
                }
            }
            *record = complete;
        }
    }
    Ok(document)
}

#[cfg(test)]
pub(super) fn catalog() -> ProviderCatalog {
    crate::model_catalog::model_catalog_test_fixtures::fixture_catalog(
        &json!({
            "providers": [
                {
                    "id": "ollama",
                    "display_name": "Ollama",
                    "classification": "local",
                    "auth": { "required": false, "env": [] }
                },
                {
                    "id": "fixture",
                    "display_name": "Fixture Cloud",
                    "classification": "hosted",
                    "auth": { "required": true, "env": ["BURIN_TEST_FIXTURE_API_KEY"] }
                },
                {
                    "id": "bedrock",
                    "classification": "hosted",
                    "auth": { "required": true, "env": [] }
                }
            ],
            "models": [
                {
                    "id": "fixture-fast-2026",
                    "name": "Fixture Fast",
                    "provider": "fixture",
                    "context_window": 128000,
                    "tool_support": {
                        "native": false,
                        "text": true,
                        "preferred_format": "json"
                    },
                    "tier": "small",
                    "capability_tags": ["tools", "vision", "thinking"],
                    "availability": "serverless",
                    "performance": {
                        "observed_ttft_ms": 820,
                        "output_tokens_per_sec": 281.2,
                        "time_to_answer_s": 7.95
                    },
                    "pricing": { "input_per_mtok": 0.25, "output_per_mtok": 1.5 }
                },
                {
                    "id": "devstral-small-2:24b",
                    "name": "Devstral Small 2 24B",
                    "provider": "ollama",
                    "context_window": 262144,
                    "runtime_context_window": 65536,
                    "tool_support": {
                        "native": false,
                        "text": true,
                        "preferred_format": "json",
                        "parity": "text_only"
                    },
                    "tier": "mid"
                }
            ],
            "aliases": [
                { "name": "fixture-fast", "model_id": "fixture-fast-2026", "provider": "fixture" },
                { "name": "devstral-small-2", "model_id": "devstral-small-2:24b", "provider": "ollama" }
            ],
            "qc_defaults": {
                "ollama": "devstral-small-2:24b"
            }
        })
        .to_string(),
    )
    .unwrap()
}

#[cfg(test)]
pub(super) fn variant_catalog() -> ProviderCatalog {
    crate::model_catalog::model_catalog_test_fixtures::fixture_catalog(
        &json!({
            "providers": [
                {
                    "id": "ollama",
                    "display_name": "Ollama",
                    "classification": "local",
                    "auth": { "required": false, "env": [] }
                },
                {
                    "id": "llamacpp",
                    "display_name": "llama.cpp",
                    "classification": "local",
                    "auth": { "required": false, "env": [] }
                },
                {
                    "id": "fixture",
                    "display_name": "Fixture Cloud",
                    "classification": "hosted",
                    "auth": { "required": true, "env": ["BURIN_TEST_FIXTURE_API_KEY"] }
                }
            ],
            "models": [
                {
                    "id": "devstral-small-2:24b",
                    "name": "Devstral Small 2 24B",
                    "provider": "ollama",
                    "context_window": 262144,
                    "runtime_context_window": 65536,
                    "tool_support": {
                        "native": false,
                        "text": true,
                        "preferred_format": "json",
                        "parity": "text_only"
                    },
                    "tier": "mid"
                },
                {
                    "id": "qwen3.6-35b-a3b-ud-q4-k-xl",
                    "name": "Qwen3.6 35B GGUF",
                    "provider": "llamacpp",
                    "context_window": 1000000,
                    "runtime_context_window": 80000,
                    "tool_support": {
                        "native": true,
                        "text": true,
                        "preferred_format": "native"
                    },
                    "tier": "frontier",
                    "capability_tags": ["tools", "thinking"]
                },
                {
                    "id": "fixture-fast-2026",
                    "name": "Fixture Fast",
                    "provider": "fixture",
                    "context_window": 128000,
                    "tool_support": {
                        "native": false,
                        "text": true,
                        "preferred_format": "json"
                    },
                    "tier": "small",
                    "capability_tags": ["tools", "vision"],
                    "availability": "serverless",
                    "pricing": { "input_per_mtok": 0.25, "output_per_mtok": 1.5 }
                }
            ],
            "aliases": [
                { "name": "local-qwen3.6", "model_id": "qwen3.6-35b-a3b-ud-q4-k-xl", "provider": "llamacpp" },
                { "name": "fixture-fast", "model_id": "fixture-fast-2026", "provider": "fixture" },
                { "name": "devstral-small-2", "model_id": "devstral-small-2:24b", "provider": "ollama" }
            ],
            "variants": [
                {
                    "id": "balanced",
                    "label": "Balanced",
                    "description": "Default hosted cost/quality route.",
                    "model_id": "fixture-fast-2026",
                    "provider": "fixture",
                    "source": "alias:fixture-fast",
                    "automatic_eligibility": {
                        "schema": "harn.automatic_model_eligibility.v1",
                        "decision": "eligible",
                        "receipts": [{
                            "kind": "tool_call_fidelity",
                            "source": "fixture-tool-ledger",
                            "observed_at": "2026-08-08",
                            "harn_version": "v0.10.61",
                            "passed": 8,
                            "trials": 10
                        }, {
                            "kind": "provider_health",
                            "source": "fixture-health-ledger",
                            "observed_at": "2026-08-08",
                            "harn_version": "v0.10.61",
                            "passed": 9,
                            "trials": 10
                        }]
                    }
                },
                {
                    "id": "local",
                    "label": "Local",
                    "description": "Best local/offline model route in the checked-in catalog.",
                    "model_id": "qwen3.6-35b-a3b-ud-q4-k-xl",
                    "provider": "llamacpp",
                    "source": "alias:local-qwen3.6"
                },
                {
                    "id": "fast",
                    "label": "Fast",
                    "description": "Lowest-latency general coding-agent route.",
                    "model_id": "fixture-fast-2026",
                    "provider": "fixture",
                    "source": "alias:fixture-fast"
                }
            ],
            "qc_defaults": {
                "ollama": "devstral-small-2:24b",
                "llamacpp": "qwen3.6-35b-a3b-ud-q4-k-xl"
            }
        })
        .to_string(),
    )
    .unwrap()
}

#[cfg(test)]
pub(super) fn family_catalog() -> ProviderCatalog {
    crate::model_catalog::model_catalog_test_fixtures::fixture_catalog(
        &json!({
            "schema_version": 5,
            "providers": [
                {
                    "id": "fixture",
                    "display_name": "Fixture Cloud",
                    "classification": "hosted",
                    "auth": { "required": false, "env": [] }
                }
            ],
            "models": [
                {
                    "id": "fixture-luna",
                    "name": "Fixture Luna",
                    "blurb": "Fast fixture model.",
                    "provider": "fixture",
                    "reasoning": { "effort_levels": ["low", "high"] }
                },
                {
                    "id": "fixture-sol",
                    "name": "Fixture Sol",
                    "blurb": "Deep fixture model.",
                    "provider": "fixture",
                    "reasoning": { "effort_levels": ["high"] }
                }
            ],
            "families": [
                {
                    "id": "fixture-family",
                    "label": "Fixture Family",
                    "plain_description": "Choose size and thinking time.",
                    "provider": "fixture",
                    "dimensions": [
                        {
                            "key": "variant",
                            "label": "Size",
                            "plain_description": "Choose a size.",
                            "kind": "model",
                            "ordered_values": [
                                {
                                    "value": "luna",
                                    "label": "Luna",
                                    "plain_description": "Fast.",
                                    "relative_cost_hint": 1,
                                    "relative_speed_hint": 5,
                                    "model_id": "fixture-luna"
                                },
                                {
                                    "value": "sol",
                                    "label": "Sol",
                                    "plain_description": "Deep.",
                                    "relative_cost_hint": 5,
                                    "relative_speed_hint": 1,
                                    "model_id": "fixture-sol"
                                }
                            ]
                        },
                        {
                            "key": "effort",
                            "label": "Thinking time",
                            "plain_description": "Choose effort.",
                            "kind": "reasoning_effort",
                            "ordered_values": [
                                {
                                    "value": "low",
                                    "label": "Low",
                                    "plain_description": "Brief.",
                                    "relative_cost_hint": 1,
                                    "relative_speed_hint": 5
                                },
                                {
                                    "value": "high",
                                    "label": "High",
                                    "plain_description": "Deep.",
                                    "relative_cost_hint": 5,
                                    "relative_speed_hint": 1
                                }
                            ]
                        }
                    ],
                    "presets": [
                        {
                            "id": "deep",
                            "label": "Deep",
                            "plain_blurb": "Deep fixture work.",
                            "coordinates": { "variant": "sol", "effort": "high" }
                        }
                    ]
                }
            ]
        })
        .to_string(),
    )
    .unwrap()
}

/// An isolated project root, so a real `.env` beside the test runner
/// cannot satisfy a case that is supposed to find nothing.
#[cfg(test)]
pub(super) fn empty_project_root() -> tempfile::TempDir {
    tempfile::TempDir::new().unwrap()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The defect bc#8101 filed: Harn's record types are
    /// `deny_unknown_fields` with almost no defaults, so a hand-rolled
    /// `{"models": [...]}` fixture stopped decoding. Nothing said so. The
    /// loader answered with the shipped catalog or with "not found", and the
    /// tests then asserted against real records or a not-found error.
    ///
    /// This falsifier fires in both directions: it fails if the hand-rolled
    /// document ever decodes (which would make this whole module pointless)
    /// and it fails if the derived document ever stops decoding.
    #[test]
    fn the_derived_document_decodes_where_a_hand_rolled_one_cannot() {
        let facts = json!({
            "models": [{
                "id": "raw-model-id",
                "name": "Friendly Model (long serving route)",
                "display_name": "Friendly Model",
                "provider": "fixture"
            }]
        })
        .to_string();

        assert!(
            serde_json::from_str::<ProviderCatalog>(&facts).is_err(),
            "a hand-rolled catalog decoded; this fixture seam would be dead weight"
        );

        let derived: ProviderCatalog =
            serde_json::from_str(&fixture_catalog_json(&facts)).expect("derived catalog decodes");
        assert_eq!(derived.models.len(), 1);
        assert_eq!(derived.models[0].id, "raw-model-id");
        assert_eq!(derived.models[0].display_name, "Friendly Model");
    }

    /// `presets` is the field the model-label fixture was missing: required,
    /// no `serde(default)`, and invisible in the failure.
    #[test]
    fn a_derived_family_carries_the_fields_the_decoder_requires() {
        let derived: ProviderCatalog = serde_json::from_str(&fixture_catalog_json(
            &json!({
                "families": [{
                    "id": "fixture-family",
                    "label": "Fixture Family",
                    "plain_description": "Fixture.",
                    "provider": "fixture",
                    "dimensions": [{
                        "key": "effort",
                        "label": "Thinking time",
                        "plain_description": "Fixture.",
                        "kind": "reasoning_effort",
                        "ordered_values": [{
                            "value": "xhigh",
                            "label": "Extra high",
                            "plain_description": "Fixture.",
                            "relative_cost_hint": 4,
                            "relative_speed_hint": 2
                        }]
                    }]
                }]
            })
            .to_string(),
        ))
        .expect("derived catalog decodes");

        assert_eq!(derived.families.len(), 1);
        assert!(derived.families[0].presets.is_empty());
        assert_eq!(derived.families[0].dimensions.len(), 1);
    }

    /// The disk seam and the in-memory seam must agree, or a test that writes
    /// a catalog and a test that builds one would be measuring two shapes.
    #[test]
    fn the_written_file_is_the_document_the_in_memory_builder_returns() {
        let facts = json!({
            "providers": [{
                "id": "fixture",
                "classification": "hosted",
                "auth": { "required": false, "env": [] }
            }],
            "models": [{ "id": "fixture-fast-2026", "name": "Fixture Fast", "provider": "fixture" }]
        })
        .to_string();
        let dir = tempfile::TempDir::new().unwrap();
        let path = crate::paths::project_provider_catalog_path(dir.path());

        write_fixture_catalog(&path, &facts);

        let written: ProviderCatalog =
            serde_json::from_str(&std::fs::read_to_string(&path).expect("catalog written"))
                .expect("written catalog decodes");
        let built = fixture_catalog(&facts).expect("built catalog");
        assert_eq!(
            serde_json::to_value(&written).unwrap(),
            serde_json::to_value(&built).unwrap()
        );
    }
}
