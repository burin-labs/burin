//! What "no model was named" resolves to.
//!
//! One question with one answer for every surface: an explicit selector wins,
//! then the ambient `HARN_LLM_*` pin the host applied from the saved user
//! choice, then the catalog-owned default. Before this was one rule, the
//! `resolve-model` probe answered the catalog default while the run the probe
//! was clearing answered the pin, so the probe reported a model no run used.

use std::path::Path;

use super::*;
use crate::test_env::EnvGuard;

const PIN_KEYS: &[&str] = &[
    "HARN_LLM_PROVIDER",
    "HARN_LLM_MODEL",
    "BURIN_PROVIDER_CATALOG_PATH",
    "BURIN_PROVIDER_CATALOG",
    "BURIN_PIPELINE_DIR",
    "BURIN_PIPELINE",
    "OLLAMA_HOST",
];

fn write_catalog(root: &Path, catalog: &ProviderCatalog) {
    crate::workspace_trust::declare_trusted_for_run(&root.to_string_lossy());
    let path = crate::paths::project_provider_catalog_path(root);
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(&path, serde_json::to_string(catalog).unwrap()).unwrap();
}

/// A checkout-shaped root whose catalog has a local default and one hosted
/// route, so "the default" and "the pin" are always distinguishable.
fn catalog_root(directory: &tempfile::TempDir) -> String {
    write_catalog(directory.path(), &model_catalog_test_fixtures::catalog());
    directory.path().to_string_lossy().into_owned()
}

#[test]
fn omitted_model_honors_the_ambient_harn_pin() {
    let guard = EnvGuard::new(PIN_KEYS);
    let directory = tempfile::tempdir().unwrap();
    let root = catalog_root(&directory);
    guard.set("HARN_LLM_PROVIDER", "fixture");
    guard.set("HARN_LLM_MODEL", "fixture-fast-2026");

    let resolved = resolve_model(&root, None).expect("pinned model resolves");

    assert_eq!(resolved.provider, "fixture");
    assert_eq!(resolved.model_id, "fixture-fast-2026");
    // The pin is a selection, not a bare pair: catalog facts still attach.
    assert_eq!(resolved.context_window, Some(128_000));
    assert_eq!(resolved.tool_format.as_deref(), Some("json"));
}

#[test]
fn a_retired_ambient_pin_is_refused_before_dispatch() {
    let guard = EnvGuard::new(PIN_KEYS);
    let directory = tempfile::tempdir().unwrap();
    let mut catalog = model_catalog_test_fixtures::catalog();
    let model = catalog
        .models
        .iter_mut()
        .find(|model| model.provider == "fixture")
        .unwrap();
    model.deprecation.status = DeprecationStatus::Deprecated;
    model.deprecation.superseded_by = Some("successor".into());
    model.wire_model = Some("retired-transport-id".into());
    let model_id = model.id.clone();
    write_catalog(directory.path(), &catalog);
    guard.set("HARN_LLM_PROVIDER", "fixture");
    for id in [&model_id, "retired-transport-id"] {
        guard.set("HARN_LLM_MODEL", id);
        let error = resolve_model(&directory.path().to_string_lossy(), None)
            .expect_err("a saved retired selection must not start a new run");
        assert!(matches!(error, ResolveError::RetiredModel { .. }));
        assert!(error.to_string().contains("successor"));
        let explicit = resolve_model(
            &directory.path().to_string_lossy(),
            Some(&format!("fixture:{id}")),
        )
        .expect_err("a transport ID must not bypass explicit retirement either");
        assert!(matches!(explicit, ResolveError::RetiredModel { .. }));
    }
}

#[test]
fn explicit_selector_wins_over_the_ambient_pin() {
    let guard = EnvGuard::new(PIN_KEYS);
    let directory = tempfile::tempdir().unwrap();
    let root = catalog_root(&directory);
    guard.set("HARN_LLM_PROVIDER", "fixture");
    guard.set("HARN_LLM_MODEL", "fixture-fast-2026");

    let resolved = resolve_model(&root, Some("devstral-small-2")).expect("explicit selector");

    assert_eq!(resolved.provider, "ollama");
    assert_eq!(resolved.model_id, "devstral-small-2:24b");
}

#[test]
fn omitted_model_without_a_pin_refuses_an_unavailable_default() {
    let guard = EnvGuard::new(PIN_KEYS);
    let directory = tempfile::tempdir().unwrap();
    let root = catalog_root(&directory);
    guard.set("OLLAMA_HOST", "http://127.0.0.1:0");

    assert_eq!(
        resolve_model(&root, None).unwrap_err().code(),
        "model_automatic_unavailable"
    );
}

#[test]
fn a_half_pin_falls_back_to_the_catalog_default() {
    let guard = EnvGuard::new(PIN_KEYS);
    let directory = tempfile::tempdir().unwrap();
    let root = catalog_root(&directory);
    guard.set("HARN_LLM_PROVIDER", "fixture");
    guard.set("OLLAMA_HOST", "http://127.0.0.1:0");

    assert_eq!(
        resolve_model(&root, None).unwrap_err().code(),
        "model_automatic_unavailable"
    );
}

#[test]
fn a_blank_pin_falls_back_to_the_catalog_default() {
    let guard = EnvGuard::new(PIN_KEYS);
    let directory = tempfile::tempdir().unwrap();
    let root = catalog_root(&directory);
    guard.set("HARN_LLM_PROVIDER", "  ");
    guard.set("HARN_LLM_MODEL", "");
    guard.set("OLLAMA_HOST", "http://127.0.0.1:0");

    assert_eq!(
        resolve_model(&root, None).unwrap_err().code(),
        "model_automatic_unavailable"
    );
}

/// A pin the catalog does not know is still the operator's pin.
///
/// Selector *strings* whose leading segment is not a catalog provider fall
/// through to the local passthrough provider. A pin is already a typed
/// provider/model pair, so it must never take that path: rewriting
/// `custom:some-model` to Ollama would silently swap the model a run uses.
#[test]
fn an_uncatalogued_pin_is_carried_through_verbatim() {
    let guard = EnvGuard::new(PIN_KEYS);
    let directory = tempfile::tempdir().unwrap();
    let root = catalog_root(&directory);
    guard.set("HARN_LLM_PROVIDER", "custom");
    guard.set("HARN_LLM_MODEL", "some-model");

    let resolved = resolve_model(&root, None).expect("verbatim pin");

    assert_eq!(resolved.provider, "custom");
    assert_eq!(resolved.model_id, "some-model");
}

/// Without a catalog there is no default to fall back to, but a pin is a
/// complete answer on its own.
#[test]
fn a_pin_resolves_without_a_catalog() {
    let guard = EnvGuard::new(PIN_KEYS);
    guard.set(
        "BURIN_PROVIDER_CATALOG_PATH",
        "/missing/provider-catalog.json",
    );
    guard.set("HARN_LLM_PROVIDER", "fixture");
    guard.set("HARN_LLM_MODEL", "fixture-fast-2026");

    let resolved = resolve_model("/missing/catalog", None).expect("pin needs no catalog");

    assert_eq!(resolved.provider, "fixture");
    assert_eq!(resolved.model_id, "fixture-fast-2026");
}
