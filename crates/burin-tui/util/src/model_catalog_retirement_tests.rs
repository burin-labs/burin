//! Retirement-gate coverage for `model_catalog`.
//!
//! Split out of `model_catalog.rs` to keep that file under the Rust
//! file-length ratchet.

use super::model_catalog_selector::resolve_from_catalog_allowing_retired;
use super::*;
use serde_json::json;

#[test]
fn automatic_defaults_skip_retired_measured_local_and_qc_targets() {
    let mut catalog = model_catalog_test_fixtures::variant_catalog();
    let initial = catalog.default_model().expect("measured default");
    assert_eq!(initial.provider, "fixture");
    catalog
        .models
        .iter_mut()
        .find(|model| model.provider == initial.provider && model.id == initial.model_id)
        .unwrap()
        .deprecation
        .status = DeprecationStatus::Deprecated;
    let local = catalog.default_model().expect("active local fallback");
    assert_eq!(local.provider, "llamacpp");
    catalog
        .models
        .iter_mut()
        .find(|model| model.provider == local.provider && model.id == local.model_id)
        .unwrap()
        .deprecation
        .status = DeprecationStatus::Deprecated;
    let qc = catalog.default_model().expect("active QC fallback");
    assert_eq!(qc.provider, "ollama");
    catalog
        .models
        .iter_mut()
        .find(|model| model.provider == qc.provider && model.id == qc.model_id)
        .unwrap()
        .deprecation
        .status = DeprecationStatus::Deprecated;
    assert!(
        catalog.default_model().is_none(),
        "no retired route can become an automatic fallback"
    );
}

#[test]
fn retired_catalog_row_is_refused_at_config_time() {
    let catalog = crate::model_catalog::model_catalog_test_fixtures::fixture_catalog(
        &json!({
            "providers": [
                { "id": "openai", "classification": "hosted", "auth": { "required": false, "env": [] } }
            ],
            "models": [
                {
                    "id": "legacy-4o",
                    "name": "Legacy 4o",
                    "provider": "openai",
                    "context_window": 128000,
                    "deprecation": {
                        "status": "deprecated",
                        "note": "Sunset already passed.",
                        "superseded_by": "successor-mini"
                    }
                },
                {
                    "id": "successor-mini",
                    "name": "Successor Mini",
                    "provider": "openai",
                    "context_window": 128000,
                    "deprecation": { "status": "active" }
                }
            ],
            "aliases": [
                { "name": "l4o", "model_id": "legacy-4o", "provider": "openai" },
                { "name": "mini", "model_id": "successor-mini", "provider": "openai" }
            ]
        })
        .to_string(),
    )
    .expect("fixture catalog parses");

    // Selecting the retired row by its canonical id fails at config time.
    let err = resolve_from_catalog(&catalog, "legacy-4o")
        .expect_err("retired row must not resolve for a new run");
    match &err {
        ResolveError::RetiredModel {
            model_id,
            superseded_by,
            ..
        } => {
            assert_eq!(model_id, "legacy-4o");
            assert_eq!(superseded_by.as_deref(), Some("successor-mini"));
        }
        other => panic!("expected RetiredModel, got {other:?}"),
    }
    let rendered = err.to_string();
    assert!(
        rendered.contains("retired") && rendered.contains("successor-mini"),
        "refusal must name the successor: {rendered}",
    );

    // The model list offers only what can be chosen, except that the model in
    // use stays visible and says that it is retired.
    let readiness = PickerHostReadiness {
        configured_providers: ["openai".into()].into_iter().collect(),
    };
    let listed = |current| {
        catalog
            .picker_entries_with_readiness(&readiness, current)
            .into_iter()
            .map(|entry| (entry.selector, entry.badge))
            .collect::<Vec<_>>()
    };
    let successor = || ("mini".to_string(), "direct key".to_string());
    assert_eq!(listed(None), [successor()]);
    assert_eq!(
        listed(Some("openai:legacy-4o")),
        [("l4o".to_string(), "retired".to_string()), successor()]
    );

    // An alias onto a retired row is refused too, and still names the
    // successor rather than degrading to "unknown alias".
    let via_alias = resolve_from_catalog(&catalog, "l4o")
        .expect_err("alias onto a retired row must not resolve");
    assert!(
        matches!(via_alias, ResolveError::RetiredModel { .. }),
        "alias path must refuse as retired, got {via_alias:?}",
    );
    assert!(via_alias.to_string().contains("successor-mini"));

    // Retirement is scoped to selection: the row is still resolvable for
    // historical reads, so recorded runs keep their model identity.
    let historical = resolve_from_catalog_allowing_retired(&catalog, "legacy-4o")
        .expect("historical resolution must still work");
    assert_eq!(historical.model_id, "legacy-4o");

    // Active rows are unaffected.
    let active =
        resolve_from_catalog(&catalog, "successor-mini").expect("active row still resolves");
    assert_eq!(active.model_id, "successor-mini");
}

#[test]
fn shipped_catalog_retires_the_legacy_openai_and_sonnet_rows() {
    // Guards the actual product catalog, not a fixture: these three ids are
    // the bc#3542 retirement set. If a future catalog regen flips any of
    // them back to active, this fails rather than silently re-opening the
    // route.
    let path = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"
    );
    let Ok(raw) = std::fs::read_to_string(path) else {
        // The bundled catalog is not present in every build context.
        return;
    };
    let catalog = ProviderCatalog::from_json_str(&raw).expect("shipped catalog parses");
    // `routing_routes` is not part of Burin's typed surface (unknown fields
    // stay Harn's), so read it as raw JSON rather than widening the struct.
    let raw_value: serde_json::Value =
        serde_json::from_str(&raw).expect("shipped catalog parses as json");
    let routes = raw_value
        .get("routing_routes")
        .and_then(|v| v.as_array())
        .expect("catalog declares routing_routes");

    for id in ["gpt-4o", "gpt-4o-mini", "claude-sonnet-4-20250514"] {
        let err = resolve_from_catalog(&catalog, id)
            .expect_err("retired id must not resolve for a new run");
        assert!(
            matches!(err, ResolveError::RetiredModel { .. }),
            "{id} must be refused as retired, got {err:?}",
        );
        assert!(
            catalog.models.iter().any(|m| m.id == id),
            "{id} must stay in the catalog for historical reads",
        );
        assert!(
            !routes.iter().any(|route| {
                route.get("model").and_then(|v| v.as_str()) == Some(id)
                    || route.get("model_id").and_then(|v| v.as_str()) == Some(id)
            }),
            "{id} must carry no routing route",
        );
    }
}
