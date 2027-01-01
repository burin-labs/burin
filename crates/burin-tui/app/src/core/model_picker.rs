//! Catalog-driven model-picker navigation.
//!
//! This state deliberately contains no provider- or family-specific branches.
//! Harn's catalog supplies the landing presets, family dimensions, labels, and
//! valid cells; the TUI only projects them into a two-level interaction.

use std::collections::HashMap;

use burin_tui_host::ProviderCredentialStore;
use burin_tui_util::model_catalog::{
    CatalogModelFamily, CatalogModelFamilyValue, ModelFamilyCell, ModelFamilySelection,
    ModelPickerAvailability, PickerHostReadiness, ProviderCatalog,
};
use burin_tui_util::provider_env::DurableCredentialSource;
use burin_tui_widgets::{ListPicker, PickerItem};

const PRESET_PREFIX: &str = "preset/";
const FAMILY_PREFIX: &str = "family/";
const MODEL_PREFIX: &str = "model/";

/// An accepted picker choice. Raw catalog aliases continue through the
/// existing selector path; family cells already carry the exact typed policy.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ModelPickerChoice {
    Selector {
        selector: String,
        label: String,
    },
    Policy {
        selection: ModelFamilySelection,
        label: String,
    },
}

/// Pure navigation state for the presets-first landing page and an optional
/// one- or two-dimensional family explorer.
#[derive(Clone, Debug)]
pub struct ModelPickerState {
    catalog: ProviderCatalog,
    landing: ListPicker,
    landing_choices: HashMap<String, ModelPickerChoice>,
    family_index: Option<usize>,
    cells: Vec<Vec<ModelFamilyCell>>,
    row: usize,
    column: usize,
}

impl ModelPickerState {
    pub fn new(project_root: &str, catalog: ProviderCatalog, current_route: Option<&str>) -> Self {
        let store = ProviderCredentialStore::default_durable_source();
        let readiness = PickerHostReadiness::resolve(
            project_root,
            &catalog,
            store
                .as_ref()
                .map(|store| store as &dyn DurableCredentialSource),
        );
        Self::with_readiness(catalog, readiness, current_route)
    }

    pub fn with_readiness(
        catalog: ProviderCatalog,
        readiness: PickerHostReadiness,
        current_route: Option<&str>,
    ) -> Self {
        let (items, landing_choices) = landing_items(&catalog, &readiness, current_route);
        Self {
            catalog,
            landing: ListPicker::new(items),
            landing_choices,
            family_index: None,
            cells: Vec::new(),
            row: 0,
            column: 0,
        }
    }

    pub fn landing(&self) -> &ListPicker {
        &self.landing
    }

    pub fn landing_mut(&mut self) -> &mut ListPicker {
        &mut self.landing
    }

    pub fn family(&self) -> Option<&CatalogModelFamily> {
        self.family_index
            .and_then(|index| self.catalog.families.get(index))
    }

    pub fn is_family_open(&self) -> bool {
        self.family_index.is_some()
    }

    pub fn selected_row(&self) -> usize {
        self.row
    }

    pub fn selected_column(&self) -> usize {
        self.column
    }

    pub fn cells(&self) -> &[Vec<ModelFamilyCell>] {
        &self.cells
    }

    pub fn column_values(&self) -> &[CatalogModelFamilyValue] {
        self.family()
            .and_then(|family| family.dimensions.first())
            .map(|dimension| dimension.ordered_values.as_slice())
            .unwrap_or(&[])
    }

    pub fn row_values(&self) -> &[CatalogModelFamilyValue] {
        self.family()
            .and_then(|family| family.dimensions.get(1))
            .map(|dimension| dimension.ordered_values.as_slice())
            .unwrap_or(&[])
    }

    pub fn move_up(&mut self) {
        if self.is_family_open() {
            self.row = self.row.saturating_sub(1);
        } else {
            self.landing.move_up();
        }
    }

    pub fn move_down(&mut self) {
        if self.is_family_open() {
            self.row = (self.row + 1).min(self.cells.len().saturating_sub(1));
        } else {
            self.landing.move_down();
        }
    }

    pub fn move_left(&mut self) {
        if self.is_family_open() {
            self.column = self.column.saturating_sub(1);
        }
    }

    pub fn move_right(&mut self) {
        if self.is_family_open() {
            let width = self.cells.get(self.row).map(Vec::len).unwrap_or(0);
            self.column = (self.column + 1).min(width.saturating_sub(1));
        }
    }

    /// Return to the presets/families landing page. `false` means there was no
    /// family page to close and the caller should dismiss the overlay instead.
    pub fn back(&mut self) -> bool {
        if self.family_index.take().is_none() {
            return false;
        }
        self.cells.clear();
        self.row = 0;
        self.column = 0;
        true
    }

    /// Enter a family or return an exact selectable policy from the current
    /// cell/landing row. Disabled cells deliberately return `None`.
    pub fn confirm(&mut self) -> Option<ModelPickerChoice> {
        if self.is_family_open() {
            let cell = self.cells.get(self.row)?.get(self.column)?;
            let selection = cell.selection.clone()?;
            return Some(ModelPickerChoice::Policy {
                label: self.selected_family_label(),
                selection,
            });
        }

        let selected_id = self.landing.selected()?.id.clone();
        if let Some(family_id) = selected_id.strip_prefix(FAMILY_PREFIX) {
            self.open_family(family_id);
            return None;
        }
        self.landing_choices.get(&selected_id).cloned()
    }

    fn open_family(&mut self, family_id: &str) {
        let Some(index) = self
            .catalog
            .families
            .iter()
            .position(|family| family.id == family_id)
        else {
            return;
        };
        let family = &self.catalog.families[index];
        if family.dimensions.is_empty() || family.dimensions.len() > 2 {
            return;
        }

        let flat_cells = self.catalog.family_cells(family_id);
        let columns = family.dimensions[0].ordered_values.len();
        if columns == 0 || flat_cells.is_empty() {
            return;
        }
        let rows = if family.dimensions.len() == 1 {
            1
        } else {
            family.dimensions[1].ordered_values.len()
        };
        if rows == 0 || flat_cells.len() != rows * columns {
            return;
        }

        // `family_cells` emits the Cartesian product with the last dimension
        // varying fastest. Transpose that stream so dimension 0 is the visual
        // column axis and dimension 1 is the visual row axis.
        self.cells = (0..rows)
            .map(|row| {
                (0..columns)
                    .map(|column| flat_cells[column * rows + row].clone())
                    .collect()
            })
            .collect();
        self.family_index = Some(index);
        self.row = 0;
        self.column = 0;
    }

    fn selected_family_label(&self) -> String {
        let Some(family) = self.family() else {
            return String::new();
        };
        let Some(cell) = self
            .cells
            .get(self.row)
            .and_then(|row| row.get(self.column))
        else {
            return family.label.clone();
        };
        let values = family.dimensions.iter().filter_map(|dimension| {
            let coordinate = cell.coordinates.get(&dimension.key)?;
            dimension
                .ordered_values
                .iter()
                .find(|value| value.value == *coordinate)
                .map(|value| value.label.as_str())
        });
        burin_tui_util::metadata_line::join_metadata(
            std::iter::once(family.label.as_str()).chain(values),
        )
    }
}

fn landing_items(
    catalog: &ProviderCatalog,
    readiness: &PickerHostReadiness,
    current_route: Option<&str>,
) -> (Vec<PickerItem>, HashMap<String, ModelPickerChoice>) {
    let mut items = Vec::new();
    let mut choices = HashMap::new();

    let presets = catalog.family_presets();
    if !presets.is_empty() {
        items.push(PickerItem::header("Presets"));
        for preset in presets {
            let id = format!("{PRESET_PREFIX}{}/{}", preset.family_id, preset.id);
            items.push(PickerItem::with_detail(
                id.clone(),
                preset.label.clone(),
                preset.plain_blurb,
            ));
            choices.insert(
                id,
                ModelPickerChoice::Policy {
                    selection: preset.selection,
                    label: preset.label,
                },
            );
        }
    }

    let usable_families = catalog.families.iter().filter(|family| {
        (1..=2).contains(&family.dimensions.len())
            && catalog
                .family_cells(&family.id)
                .iter()
                .any(ModelFamilyCell::is_enabled)
    });
    let mut family_items = Vec::new();
    for family in usable_families {
        family_items.push(PickerItem::with_detail(
            format!("{FAMILY_PREFIX}{}", family.id),
            family.label.clone(),
            family.plain_description.clone(),
        ));
    }
    if !family_items.is_empty() {
        items.push(PickerItem::header("Explore a model family"));
        items.extend(family_items);
    }

    let raw_entries = catalog.picker_entries_with_readiness(readiness, current_route);
    let mut current_availability: Option<ModelPickerAvailability> = None;
    let mut current_provider: Option<String> = None;
    for entry in raw_entries {
        if current_availability != Some(entry.availability) {
            items.push(PickerItem::header(entry.availability.header_label()));
            current_availability = Some(entry.availability);
            current_provider = None;
        }
        if current_provider.as_deref() != Some(entry.provider_id.as_str()) {
            items.push(PickerItem::header(format!(
                "{}, {}",
                entry.availability.header_label(),
                entry.provider_display
            )));
            current_provider = Some(entry.provider_id.clone());
        }
        let id = format!("{MODEL_PREFIX}{}", entry.selector);
        let detail = entry.detail.clone();
        let mut item = PickerItem::with_badge_detail(
            id.clone(),
            entry.label.clone(),
            entry.badge.clone(),
            detail,
        )
        .with_keywords(entry.keywords.clone());
        item.aliases = entry.aliases;
        items.push(item);
        choices.insert(
            id,
            ModelPickerChoice::Selector {
                selector: entry.served_route,
                label: entry.label,
            },
        );
    }

    (items, choices)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn catalog() -> ProviderCatalog {
        burin_tui_util::model_catalog::model_catalog_test_fixtures::fixture_catalog(
            &json!({
                "schema_version": 5,
                "providers": [{
                    "id": "fixture",
                    "display_name": "Fixture Cloud",
                    "classification": "hosted",
                    "auth": { "required": false, "env": [] }
                }],
                "models": [
                    {
                        "id": "small",
                        "name": "Small",
                        "provider": "fixture",
                        "reasoning": { "effort_levels": ["low", "high"] }
                    },
                    {
                        "id": "large",
                        "name": "Large",
                        "provider": "fixture",
                        "reasoning": { "effort_levels": ["high"] }
                    }
                ],
                "aliases": [
                    { "name": "fixture-small", "model_id": "small", "provider": "fixture" }
                ],
                "families": [{
                    "id": "fixture-family",
                    "label": "Fixture Family",
                    "plain_description": "Choose size and thinking time.",
                    "provider": "fixture",
                    "dimensions": [
                        {
                            "key": "size",
                            "label": "Size",
                            "plain_description": "Capability.",
                            "kind": "model",
                            "ordered_values": [
                                { "value": "small", "label": "Small", "plain_description": "Quick.", "relative_cost_hint": 1, "relative_speed_hint": 5, "model_id": "small" },
                                { "value": "large", "label": "Large", "plain_description": "Deep.", "relative_cost_hint": 5, "relative_speed_hint": 1, "model_id": "large" }
                            ]
                        },
                        {
                            "key": "effort",
                            "label": "Thinking time",
                            "plain_description": "Reasoning.",
                            "kind": "reasoning_effort",
                            "ordered_values": [
                                { "value": "low", "label": "Low", "plain_description": "Brief.", "relative_cost_hint": 1, "relative_speed_hint": 5 },
                                { "value": "high", "label": "High", "plain_description": "Long.", "relative_cost_hint": 5, "relative_speed_hint": 1 }
                            ]
                        }
                    ],
                    "presets": [{
                        "id": "fast",
                        "label": "Fast",
                        "plain_blurb": "Quick and inexpensive.",
                        "coordinates": { "size": "small", "effort": "low" }
                    }]
                }]
            })
            .to_string(),
        )
        .expect("catalog")
    }

    #[test]
    fn landing_orders_presets_families_then_availability_grouped_models() {
        let readiness = PickerHostReadiness {
            configured_providers: ["fixture".into()].into_iter().collect(),
        };
        let state = ModelPickerState::with_readiness(catalog(), readiness, None);
        let labels = state
            .landing()
            .filtered_items()
            .into_iter()
            .map(|item| item.label.as_str())
            .collect::<Vec<_>>();
        assert_eq!(
            labels,
            [
                "Presets",
                "Fast",
                "Explore a model family",
                "Fixture Family",
                "Configured hosted providers",
                "Configured hosted providers, Fixture Cloud",
                "Small",
            ]
        );
    }

    #[test]
    fn landing_search_matches_provider_synonyms() {
        let readiness = PickerHostReadiness {
            configured_providers: Default::default(),
        };
        let mut catalog = catalog();
        catalog
            .aliases
            .push(burin_tui_util::model_catalog::CatalogAlias {
                name: "groq-gpt-oss-120b".into(),
                model_id: "large".into(),
                provider: "fixture".into(),
                tool_format: None,
                tool_calling: None,
            });
        catalog.models[1].name = "GPT-OSS 120B (Groq)".into();
        catalog.models[1].display_name = "GPT-OSS 120B".into();
        catalog.models[1].logical_model = Some("openai-gpt-oss-120b".into());
        catalog.providers[0].display_name = "Groq".into();
        let mut state = ModelPickerState::with_readiness(catalog, readiness, None);
        for query in ["groq", "gpt oss", "120b"] {
            state.landing_mut().set_query(query);
            let labels = state
                .landing()
                .filtered_items()
                .into_iter()
                .filter(|item| !item.is_header)
                .map(|item| item.label.as_str())
                .collect::<Vec<_>>();
            assert!(
                labels
                    .iter()
                    .any(|label| label.contains("GPT-OSS") || label.contains("120")),
                "query {query:?} should find Groq OSS row, got {labels:?}"
            );
        }
    }

    #[test]
    fn a_model_has_one_row_however_many_names_it_has() {
        let readiness = PickerHostReadiness {
            configured_providers: ["fixture".into()].into_iter().collect(),
        };
        let mut catalog = catalog();
        let mut second = catalog.aliases[0].clone();
        second.name = "quick-one".into();
        catalog.aliases.push(second);
        let mut state = ModelPickerState::with_readiness(catalog, readiness, None);
        let rows = |state: &ModelPickerState| {
            let items = state.landing().filtered_items();
            items.iter().filter(|item| item.label == "Small").count()
        };
        assert_eq!(rows(&state), 1);
        for name in ["fixture-small", "quick-one"] {
            state.landing_mut().set_query(name);
            assert_eq!(rows(&state), 1, "{name}");
            assert_eq!(
                state.confirm(),
                Some(ModelPickerChoice::Selector {
                    selector: "fixture:small".into(),
                    label: "Small".into(),
                })
            );
        }
    }

    #[test]
    fn keyboard_skips_availability_and_provider_headers() {
        let readiness = PickerHostReadiness {
            configured_providers: ["fixture".into()].into_iter().collect(),
        };
        let mut state = ModelPickerState::with_readiness(catalog(), readiness, None);
        // Land on first selectable (Fast preset), step into family, then models.
        assert_eq!(
            state.landing().selected().map(|item| item.label.as_str()),
            Some("Fast")
        );
        state.move_down();
        assert_eq!(
            state.landing().selected().map(|item| item.label.as_str()),
            Some("Fixture Family")
        );
        state.move_down();
        assert_eq!(
            state.landing().selected().map(|item| item.label.as_str()),
            Some("Small")
        );
    }

    #[test]
    fn preset_returns_exact_catalog_policy() {
        let mut state = ModelPickerState::new("", catalog(), None);
        assert_eq!(
            state.confirm(),
            Some(ModelPickerChoice::Policy {
                selection: ModelFamilySelection {
                    provider: "fixture".to_string(),
                    model_id: "small".to_string(),
                    reasoning_effort: Some("low".to_string()),
                },
                label: "Fast".to_string(),
            })
        );
    }

    #[test]
    fn family_grid_uses_dimension_zero_as_columns_and_marks_invalid_cells() {
        let mut state = ModelPickerState::new("", catalog(), None);
        state.landing_mut().move_down();
        assert_eq!(state.confirm(), None);
        assert!(state.is_family_open());
        assert_eq!(state.cells().len(), 2);
        assert_eq!(state.cells()[0].len(), 2);
        assert!(state.cells()[0][0].is_enabled());
        assert!(!state.cells()[0][1].is_enabled());
        assert!(state.cells()[1][0].is_enabled());
        assert!(state.cells()[1][1].is_enabled());

        state.move_down();
        state.move_right();
        assert_eq!(
            state.confirm(),
            Some(ModelPickerChoice::Policy {
                selection: ModelFamilySelection {
                    provider: "fixture".to_string(),
                    model_id: "large".to_string(),
                    reasoning_effort: Some("high".to_string()),
                },
                label: "Fixture Family, Large, High".to_string(),
            })
        );
    }

    #[test]
    fn back_returns_to_landing_without_losing_selection() {
        let mut state = ModelPickerState::new("", catalog(), None);
        state.landing_mut().move_down();
        state.confirm();
        assert!(state.back());
        assert!(!state.is_family_open());
        assert!(!state.back());
        assert_eq!(
            state.landing().selected().map(|item| item.label.as_str()),
            Some("Fixture Family")
        );
    }

    #[test]
    fn unknown_family_dimensions_do_not_create_dead_landing_rows() {
        let mut catalog = catalog();
        let third_dimension = catalog.families[0].dimensions[0].clone();
        catalog.families[0].dimensions.push(third_dimension);
        let state = ModelPickerState::new("", catalog, None);
        assert!(!state
            .landing()
            .filtered_items()
            .iter()
            .any(|item| item.label == "Fixture Family"));
    }
}
