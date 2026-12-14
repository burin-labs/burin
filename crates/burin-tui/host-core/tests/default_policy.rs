use burin_host_core::*;
use serde_json::{json, Value};

fn fixture(preferred: bool) -> HostCoreCatalog {
    let mut catalog: Value = serde_json::from_str(include_str!(
        "../../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"
    ))
    .unwrap();
    let mut provider = catalog["providers"][0].clone();
    provider["id"] = json!("ollama");
    provider["classification"] = json!("local");
    let mut other = provider.clone();
    other["id"] = json!("other");
    catalog["providers"] = json!([provider, other]);
    let mut models = Vec::new();
    for (provider, id, retired) in [
        ("ollama", "preferred", false),
        ("ollama", "qc", false),
        ("ollama", "untagged", false),
        ("ollama", "retired", true),
        ("other", "other-qc", false),
    ] {
        let mut model = catalog["models"][0].clone();
        model["provider"] = json!(provider);
        model["id"] = json!(id);
        model["wire_model"] = Value::Null;
        model["deprecation"]["status"] = if retired {
            json!("deprecated")
        } else {
            json!("active")
        };
        models.push(model);
    }
    catalog["models"] = json!(models);
    let mut variant = catalog["variants"][0].clone();
    variant["id"] = json!("local");
    variant["provider"] = json!("ollama");
    variant["model_id"] = json!("preferred");
    variant["automatic_eligibility"] = Value::Null;
    catalog["variants"] = if preferred {
        json!([variant])
    } else {
        json!([])
    };
    catalog["qc_defaults"] = if preferred {
        json!({"ollama":"qc", "other":"other-qc"})
    } else {
        json!({})
    };
    catalog["aliases"] = json!([]);
    catalog["families"] = json!([]);
    catalog["routing_routes"] = json!([]);
    HostCoreCatalog::new(catalog.to_string()).unwrap()
}

fn measured(provider: &str, models: &[&str]) -> Vec<ProviderInventoryEntry> {
    vec![ProviderInventoryEntry {
        provider: provider.to_owned(),
        inventory: ProviderInventory::Measured {
            model_ids: models.iter().map(|id| id.to_string()).collect(),
        },
    }]
}

#[test]
fn shared_local_default_cases_reach_the_policy_owner() {
    let cases: Value = serde_json::from_str(include_str!(
        "../../../../spec/local-model-default-cases.json"
    ))
    .unwrap();
    let catalog = fixture(true);
    let cases = cases["cases"].as_array().unwrap();
    assert!(!cases.is_empty());
    for case in cases {
        let inventory = match case["served"].as_array() {
            None => Vec::new(),
            Some(models) => measured(
                case["provider"].as_str().unwrap_or("ollama"),
                &models
                    .iter()
                    .map(|model| model.as_str().unwrap())
                    .collect::<Vec<_>>(),
            ),
        };
        let actual = catalog
            .select_default_model(DefaultModelSupply::Local, inventory)
            .unwrap()
            .unwrap();
        assert_eq!(
            actual.model_id,
            case["expected"].as_str().unwrap(),
            "{}",
            case["name"]
        );
    }
}

#[test]
fn missing_preference_requires_measured_active_supply() {
    let catalog = fixture(false);
    assert_eq!(
        catalog
            .select_default_model(DefaultModelSupply::Local, Vec::new())
            .unwrap(),
        None
    );
    assert_eq!(
        catalog
            .select_default_model(DefaultModelSupply::Local, measured("ollama", &[]))
            .unwrap(),
        None
    );
    assert_eq!(
        catalog
            .select_default_model(DefaultModelSupply::Local, measured("ollama", &["retired"]))
            .unwrap(),
        None
    );
    assert_eq!(
        catalog
            .select_default_model(DefaultModelSupply::Local, measured("ollama", &["qc"]))
            .unwrap()
            .unwrap()
            .model_id,
        "qc"
    );
}

#[test]
fn membership_preserves_unknown_empty_and_provider_specific_tags() {
    let catalog = fixture(true);
    assert_eq!(
        catalog
            .contains("ollama".into(), "untagged".into(), Vec::new())
            .unwrap(),
        ModelMembership::Unknown
    );
    assert_eq!(
        catalog
            .contains("ollama".into(), "untagged".into(), measured("ollama", &[]))
            .unwrap(),
        ModelMembership::Absent
    );
    assert_eq!(
        catalog
            .contains(
                "OLLAMA".into(),
                "untagged".into(),
                measured("Ollama", &["untagged:latest"])
            )
            .unwrap(),
        ModelMembership::Installed
    );
    assert_eq!(
        catalog
            .contains(
                "other".into(),
                "untagged".into(),
                measured("other", &["untagged:latest"])
            )
            .unwrap(),
        ModelMembership::Absent
    );
}

#[test]
fn malformed_boundaries_refuse_without_echoing_input() {
    assert_eq!(
        HostCoreCatalog::new("secret-invalid-input".into()).unwrap_err(),
        HostCoreError::InvalidCatalog
    );
    let catalog = fixture(true);
    let mut inventory = measured("ollama", &["qc"]);
    inventory.extend(measured("OLLAMA", &["preferred"]));
    assert_eq!(
        catalog
            .select_default_model(DefaultModelSupply::Local, inventory)
            .unwrap_err(),
        HostCoreError::InvalidInventory
    );
    assert_eq!(
        HostCoreError::InvalidCatalog.to_string(),
        "Invalid provider catalog"
    );
}

#[test]
fn populated_unsupported_catalog_identity_is_refused() {
    let source = include_str!(
        "../../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"
    );
    assert!(HostCoreCatalog::new(source.to_owned()).is_ok());
    let catalog: Value = serde_json::from_str(source).unwrap();
    let positional = json!([
        catalog["schema_version"],
        catalog["schema"],
        catalog["generated_by"],
        catalog["providers"],
        catalog["models"],
        catalog["aliases"],
        catalog["variants"],
        catalog["families"],
        catalog["routing_routes"],
        catalog["qc_defaults"]
    ]);
    // Serde's struct sequence form is populated and typed, but is not the
    // catalog JSON object contract accepted by the native boundary.
    assert!(
        matches!(
            HostCoreCatalog::new(positional.to_string()),
            Err(HostCoreError::InvalidCatalog)
        ),
        "positional catalog input must be refused"
    );
    for field in ["schema_version", "schema"] {
        let mut catalog: Value = serde_json::from_str(source).unwrap();
        assert!(!catalog["models"].as_array().unwrap().is_empty());
        catalog[field] = if field == "schema_version" {
            json!(u32::MAX)
        } else {
            json!("https://unattested.invalid/catalog.json")
        };
        assert_eq!(
            HostCoreCatalog::new(catalog.to_string()).unwrap_err(),
            HostCoreError::InvalidCatalog
        );
    }
}

#[test]
fn the_recommended_local_model_is_named_even_when_selection_settles_for_another() {
    let catalog = fixture(true);
    let selected = catalog
        .select_default_model(DefaultModelSupply::Local, measured("ollama", &["qc"]))
        .unwrap()
        .unwrap();
    assert_eq!(selected.model_id, "qc");
    // The surface offers `qc` and names `preferred` as the one to pull.
    assert_eq!(
        catalog.recommended_local_model().unwrap().model_id,
        "preferred"
    );
    // A provider's own default comes from the catalog, never catalog order.
    assert_eq!(
        catalog
            .default_model_for_provider("other")
            .unwrap()
            .model_id,
        "other-qc"
    );
    assert_eq!(fixture(false).recommended_local_model(), None);
}
