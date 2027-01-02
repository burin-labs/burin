use super::*;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

#[test]
fn generated_catalog_matches_burin_overlay_aliases_models_and_defaults() {
    let repo_root = repo_root();
    let catalog = ProviderCatalog::load(
        repo_root.join("Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"),
    )
    .expect("generated provider catalog loads");
    assert!(
        catalog.schema_version > 0,
        "generated catalog carries its Harn-owned schema identity"
    );
    // Found by what it is, not by an id a catalog refresh renames.
    let family = catalog
        .families
        .iter()
        .find(|family| family.provider == "openai")
        .expect("generated model family is retained");
    assert_eq!(
        family
            .dimensions
            .iter()
            .map(|dimension| dimension.key.as_str())
            .collect::<Vec<_>>(),
        ["variant", "effort"]
    );
    assert_eq!(
        catalog
            .family_presets()
            .iter()
            .map(|preset| preset.id.as_str())
            .collect::<Vec<_>>(),
        ["fast", "balanced", "deep"]
    );
    let cells = catalog.family_cells(&family.id);
    assert_eq!(
        cells.len(),
        family
            .dimensions
            .iter()
            .map(|dimension| dimension.ordered_values.len())
            .product::<usize>()
    );
    assert!(cells.len() > 1, "the family grid has more than one cell");
    assert!(cells.iter().all(ModelFamilyCell::is_enabled));
    let overlay_path = repo_root.join("Sources/BurinCore/Resources/providers.toml");
    let overlay = std::fs::read_to_string(&overlay_path).expect("providers.toml is readable");
    let overlay: toml::Value = toml::from_str(&overlay).expect("providers.toml parses");

    let catalog_providers: HashSet<&str> = catalog
        .providers
        .iter()
        .map(|provider| provider.id.as_str())
        .collect();
    let catalog_aliases: HashMap<&str, (&str, &str)> = catalog
        .aliases
        .iter()
        .map(|alias| {
            (
                alias.name.as_str(),
                (alias.provider.as_str(), alias.model_id.as_str()),
            )
        })
        .collect();
    let catalog_models: HashMap<(&str, &str), &CatalogModel> = catalog
        .models
        .iter()
        .map(|model| ((model.provider.as_str(), model.id.as_str()), model))
        .collect();

    for provider in table_keys(&overlay, "providers") {
        assert!(
            catalog_providers.contains(provider.as_str()),
            "provider-catalog.json is stale: missing provider {provider}"
        );
    }

    if let Some(aliases) = overlay.get("aliases").and_then(toml::Value::as_table) {
        for (name, value) in aliases {
            let provider = value
                .get("provider")
                .and_then(toml::Value::as_str)
                .expect("alias provider");
            let model_id = value
                .get("id")
                .and_then(toml::Value::as_str)
                .expect("alias id");
            assert_eq!(
                catalog_aliases.get(name.as_str()).copied(),
                Some((provider, model_id)),
                "provider-catalog.json is stale: alias {name}"
            );
        }
    }

    if let Some(models) = overlay.get("models").and_then(toml::Value::as_table) {
        for (model_id, value) in models {
            let provider = value
                .get("provider")
                .and_then(toml::Value::as_str)
                .expect("model provider");
            assert!(
                catalog_models.contains_key(&(provider, model_id.as_str())),
                "provider-catalog.json is stale: model {provider}/{model_id}"
            );
        }
    }

    if let Some(defaults) = overlay.get("qc_defaults").and_then(toml::Value::as_table) {
        for (provider, value) in defaults {
            let model_id = value.as_str().expect("qc default model");
            assert_eq!(
                catalog.qc_defaults.get(provider).map(String::as_str),
                Some(model_id),
                "provider-catalog.json is stale: qc default {provider}"
            );
        }
    }
}

#[test]
fn local_vllm_gemma4_served_names_resolve_their_full_context_window() {
    let _environment =
        crate::test_env::EnvGuard::new(&[crate::workspace_authority::WORKSPACE_AUTHORITY_ENV]);
    // Every `--served-model-name` emitted by scripts/local-vllm-gemma4.sh must
    // have a `[models]` row in providers.toml so the provider-qualified
    // selector resolves the real 131072 served window. A missing row resolves
    // to context_window: None / effective 0, which silently throttles the run
    // to the model_window==0 compaction fallback and makes its eval numbers
    // non-comparable to sibling variants that DO have a row. Regression guard
    // for the NVFP4 (Blackwell/RTX-50) variant, which was served with no row.
    let repo_root = repo_root();
    let catalog = ProviderCatalog::load_for_project(&repo_root.to_string_lossy())
        .expect("generated provider catalog loads");

    for served_name in [
        "gemma-4-e2b-it",
        "gemma-4-e4b-it",
        "gemma-4-26b-a4b-it",
        "gemma-4-26b-a4b-it-fp8",
        "gemma-4-26b-a4b-it-nvfp4",
        "gemma-4-31b-it",
    ] {
        let selector = format!("local:{served_name}");
        let resolved = resolve_from_catalog(&catalog, &selector)
            .unwrap_or_else(|_| panic!("local served name resolves: {selector}"));
        assert_eq!(resolved.provider, "local", "{selector}");
        assert_eq!(resolved.model_id, served_name, "{selector}");
        assert_eq!(
            resolved.context_window,
            Some(131_072),
            "{selector} must resolve its full served context window (missing \
             providers.toml [models] row throttles compaction)"
        );
        assert_eq!(
            resolved.effective_context_window(),
            Some(131_072),
            "{selector}"
        );
    }
}

#[test]
fn a_shortcut_in_the_model_list_carries_only_its_model() {
    // The list sends a row's route. That loses nothing only while a shortcut's
    // own name resolves to exactly the same model and settings.
    let catalog = ProviderCatalog::load(
        repo_root().join("Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"),
    )
    .expect("generated provider catalog loads");
    let readiness = PickerHostReadiness {
        configured_providers: Default::default(),
    };
    let mut shortcuts = catalog.picker_entries_with_readiness(&readiness, None);
    shortcuts.retain(|entry| entry.is_preset);
    assert_eq!(shortcuts.len(), catalog.variants.len());
    assert!(!shortcuts.is_empty());
    for entry in shortcuts {
        assert_eq!(
            resolve_from_catalog(&catalog, &entry.selector),
            resolve_from_catalog(&catalog, &entry.served_route),
            "{}",
            entry.selector
        );
    }
}

fn repo_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .canonicalize()
        .expect("repo root")
}

fn table_keys(value: &toml::Value, key: &str) -> Vec<String> {
    value
        .get(key)
        .and_then(toml::Value::as_table)
        .map(|table| table.keys().cloned().collect())
        .unwrap_or_default()
}
