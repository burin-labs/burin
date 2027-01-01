use burin_tui_host::SelectedModel;
use burin_tui_util::model_catalog;

/// Display projection of the active model and its optional speed/quality tier.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ModelLabel {
    pub name: String,
    pub tier: Option<String>,
}

impl ModelLabel {
    pub fn combined(&self) -> String {
        match &self.tier {
            Some(tier) => format!("{}, {tier}", self.name),
            None => self.name.clone(),
        }
    }
}

impl From<&str> for ModelLabel {
    fn from(name: &str) -> Self {
        Self {
            name: name.to_string(),
            tier: None,
        }
    }
}

pub(crate) fn selected_model_label(project_root: &str, selection: &SelectedModel) -> ModelLabel {
    let provider = selection.provider.trim();
    let model_id = selection.model.trim();
    let reasoning_effort = selection.reasoning_effort.trim();
    let catalog = model_catalog::ProviderCatalog::load_for_project(project_root);
    let display_model = catalog
        .as_ref()
        .and_then(|catalog| catalog.model_for_display(provider, model_id));
    let display_provider = display_model.map_or(provider, |model| model.provider.as_str());
    let display_model_id = display_model.map_or(model_id, |model| model.id.as_str());
    let api_route = catalog.as_ref().is_some_and(|catalog| {
        catalog.providers.iter().any(|entry| {
            entry.id == provider
                && entry.classification == model_catalog::ProviderClassification::Hosted
        })
    });
    let friendly_model = display_model.and_then(|model| {
        [model.display_name.as_str(), model.name.as_str()]
            .into_iter()
            .find(|name| !name.is_empty())
    });
    let friendly_effort = catalog.as_ref().and_then(|catalog| {
        catalog
            .families
            .iter()
            .filter(|family| {
                family.provider == display_provider
                    && (family.model_id.as_deref() == Some(display_model_id)
                        || family
                            .dimensions
                            .iter()
                            .filter(|dimension| {
                                dimension.kind == model_catalog::ModelFamilyDimensionKind::Model
                            })
                            .flat_map(|dimension| &dimension.ordered_values)
                            .any(|value| value.model_id.as_deref() == Some(display_model_id)))
            })
            .flat_map(|family| &family.dimensions)
            .find(|dimension| {
                dimension.kind == model_catalog::ModelFamilyDimensionKind::ReasoningEffort
            })
            .and_then(|dimension| {
                dimension
                    .ordered_values
                    .iter()
                    .find(|value| value.value == reasoning_effort)
            })
            .map(|value| value.label.as_str())
    });
    match (provider.is_empty(), model_id.is_empty()) {
        (true, true) => ModelLabel::from("auto"),
        (true, false) => ModelLabel::from(friendly_model.unwrap_or(model_id)),
        (false, true) => ModelLabel::from(provider),
        (false, false) => ModelLabel {
            name: friendly_model
                .map(str::to_string)
                .map(|name| {
                    if api_route {
                        format!("{name} (API)")
                    } else {
                        name
                    }
                })
                .unwrap_or_else(|| format!("{provider}:{model_id}")),
            // Only show a user-selected level; automatic effort may differ
            // between the main task and bounded helper calls.
            tier: if reasoning_effort.is_empty() {
                None
            } else {
                Some(friendly_effort.unwrap_or(reasoning_effort).to_string())
            },
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn catalog_projects_friendly_name_and_tier() {
        let _guard = crate::core::tests::EnvGuard::new(&[
            "BURIN_PROVIDER_CATALOG_PATH",
            "BURIN_PROVIDER_CATALOG",
            "BURIN_PIPELINE_DIR",
            "BURIN_PIPELINE",
        ]);
        let dir = tempfile::tempdir().expect("temp dir");
        burin_tui_util::workspace_trust::declare_trusted_for_run(&dir.path().to_string_lossy());
        burin_tui_util::model_catalog::model_catalog_test_fixtures::write_fixture_catalog(
            &burin_tui_util::paths::project_provider_catalog_path(dir.path()),
            &serde_json::json!({
                "providers": [{"id": "fixture", "classification": "hosted"}],
                "models": [{
                    "id": "raw-model-id",
                    "name": "Friendly Model (long serving route)",
                    "display_name": "Friendly Model",
                    "provider": "fixture"
                }],
                "families": [{
                    "id": "other-family",
                    "label": "Other Family",
                    "plain_description": "Fixture.",
                    "provider": "fixture",
                    "model_id": "other-model-id",
                    "dimensions": [{
                        "key": "effort",
                        "label": "Thinking time",
                        "plain_description": "Fixture.",
                        "kind": "reasoning_effort",
                        "ordered_values": [{
                            "value": "xhigh",
                            "label": "Wrong family tier",
                            "plain_description": "Fixture.",
                            "relative_cost_hint": 4,
                            "relative_speed_hint": 2
                        }]
                    }]
                }, {
                    "id": "fixture-family",
                    "label": "Fixture Family",
                    "plain_description": "Fixture.",
                    "provider": "fixture",
                    "dimensions": [{
                        "key": "model",
                        "label": "Model",
                        "plain_description": "Fixture.",
                        "kind": "model",
                        "ordered_values": [{
                            "value": "friendly",
                            "label": "Friendly Model",
                            "plain_description": "Fixture.",
                            "relative_cost_hint": 1,
                            "relative_speed_hint": 1,
                            "model_id": "raw-model-id"
                        }]
                    }, {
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
        );
        let selection = SelectedModel {
            provider: "fixture".to_string(),
            model: "raw-model-id".to_string(),
            reasoning_effort: "xhigh".to_string(),
            tool_format: String::new(),
            context_window: None,
        };

        let label = selected_model_label(&dir.path().to_string_lossy(), &selection);
        assert_eq!(
            label,
            ModelLabel {
                name: "Friendly Model (API)".to_string(),
                tier: Some("Extra high".to_string()),
            }
        );
        assert_eq!(label.combined(), "Friendly Model (API), Extra high");

        let app =
            crate::core::App::new_with_project_root(dir.path().to_string_lossy().into_owned());
        app.host_session_controls
            .set_selected_model("fixture", "raw-model-id", 0, None);
        for width in [80, 120] {
            let view = app.view();
            let terminal = crate::view::tests::draw_to_backend(&view, width, 8);
            let painted = terminal.backend().to_string();
            assert!(painted.contains("model: Friendly Model"), "{painted}");
            assert!(!painted.contains("fixture:raw-model-id"), "{painted}");
        }
        assert_eq!(app.view().model_label.name, "Friendly Model (API)");
    }

    /// bc#8750. Effort changes cost and latency, so the bar that names the
    /// model must say something about it. A user saw a bare `GPT 5.6 Sol`
    /// because they had chosen no effort, and Burin then sends none, letting the
    /// provider apply its own.
    ///
    /// The falsifier has two halves, because either alone passes vacuously.
    /// A model that TAKES an effort and has none chosen must say the choice is
    /// unmade; a model that takes no effort at all must stay silent rather
    /// than advertise a control it does not have.
    #[test]
    fn an_unchosen_effort_is_omitted_and_a_chosen_level_is_visible() {
        let _guard = crate::core::tests::EnvGuard::new(&[
            "BURIN_PROVIDER_CATALOG_PATH",
            "BURIN_PROVIDER_CATALOG",
            "BURIN_PIPELINE_DIR",
            "BURIN_PIPELINE",
        ]);
        let dir = tempfile::tempdir().expect("temp dir");
        burin_tui_util::model_catalog::model_catalog_test_fixtures::write_fixture_catalog(
            &burin_tui_util::paths::project_provider_catalog_path(dir.path()),
            &serde_json::json!({
                "models": [{
                    "id": "thinker",
                    "name": "Thinker",
                    "display_name": "Thinker",
                    "provider": "fixture",
                    "reasoning": { "effort_levels": ["low", "medium", "high"] }
                }, {
                    "id": "plain",
                    "name": "Plain",
                    "display_name": "Plain",
                    "provider": "fixture"
                }]
            })
            .to_string(),
        );
        let root = dir.path().to_string_lossy().to_string();

        let unchosen = selected_model_label(
            &root,
            &SelectedModel {
                provider: "fixture".to_string(),
                model: "thinker".to_string(),
                reasoning_effort: String::new(),
                tool_format: String::new(),
                context_window: None,
            },
        );
        assert_eq!(
            unchosen.tier, None,
            "an unpinned effort does not belong in the header"
        );

        let no_control = selected_model_label(
            &root,
            &SelectedModel {
                provider: "fixture".to_string(),
                model: "plain".to_string(),
                reasoning_effort: String::new(),
                tool_format: String::new(),
                context_window: None,
            },
        );
        assert_eq!(
            no_control.tier, None,
            "a model with no effort levels must not advertise a control it lacks"
        );

        // And a chosen effort still wins over the unchosen wording.
        let chosen = selected_model_label(
            &root,
            &SelectedModel {
                provider: "fixture".to_string(),
                model: "thinker".to_string(),
                reasoning_effort: "high".to_string(),
                tool_format: String::new(),
                context_window: None,
            },
        );
        assert_eq!(chosen.tier.as_deref(), Some("high"));
    }
}
