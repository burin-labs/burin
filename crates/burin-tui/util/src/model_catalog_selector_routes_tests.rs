//! The projection must be what the resolver says today, and must be able to
//! say something wrong.

use std::path::PathBuf;

use serde_json::json;

use super::*;
use crate::paths::find_repo_file;

const ARTIFACT_REL: &str = "Sources/BurinCore/Resources/selector-routes.generated.json";

fn catalog_path() -> PathBuf {
    find_repo_file("Sources/BurinCore/Resources/provider-catalog/provider-catalog.json")
        .expect("bundled provider catalog")
}

fn repo_catalog() -> ProviderCatalog {
    ProviderCatalog::load(catalog_path()).expect("catalog parses")
}

/// Where the artifact belongs, derived from the catalog it projects rather than
/// from the artifact itself — so regeneration works when the file is absent.
fn artifact_path() -> PathBuf {
    catalog_path()
        .parent()
        .and_then(|dir| dir.parent())
        .expect("catalog sits under Resources/provider-catalog")
        .join("selector-routes.generated.json")
}

/// The drift check.
///
/// Falsifier: change one route in the committed artifact, or change a resolver
/// arm, and this fails until the artifact is regenerated.
#[test]
fn selector_routes_artifact_is_current() {
    let rendered = render_selector_routes(&repo_catalog());

    let committed = std::fs::read_to_string(artifact_path()).unwrap_or_else(|error| {
        panic!(
            "{ARTIFACT_REL} is unreadable ({error}). Regenerate it with generate-selector-routes."
        )
    });
    if committed == rendered {
        return;
    }

    let first_diff = committed
        .lines()
        .zip(rendered.lines())
        .enumerate()
        .find(|(_, (a, b))| a != b)
        .map(|(index, (a, b))| format!("line {}:\n  committed: {a}\n  rendered:  {b}", index + 1))
        .unwrap_or_else(|| {
            format!(
                "length differs: committed {} lines, rendered {} lines",
                committed.lines().count(),
                rendered.lines().count()
            )
        });
    panic!(
        "{ARTIFACT_REL} is stale relative to the selector resolver.\n{first_diff}\n\n\
         Regenerate with generate-selector-routes and commit the result."
    );
}

/// Negative control for the check above.
///
/// A comparison against an empty or trivial document would pass vacuously, so
/// assert the projection actually covers the catalog and carries both statuses.
#[test]
fn the_projection_covers_the_catalog_and_carries_both_statuses() {
    let catalog = repo_catalog();
    let projection = build_selector_routes(&catalog);

    assert_eq!(projection.schema, SELECTOR_ROUTES_SCHEMA);
    assert!(
        projection.routes.len() > 400,
        "implausibly small projection: {} routes",
        projection.routes.len()
    );
    // Every catalog variant id must be present. These are exactly the selectors
    // the harness grammar used to resolve to nothing.
    for variant in &catalog.variants {
        assert!(
            projection
                .routes
                .iter()
                .any(|route| route.selector == variant.id),
            "variant '{}' missing from the projection",
            variant.id
        );
    }
    assert!(
        projection.routes.iter().any(|route| route.status == "ok"),
        "no live route in the projection"
    );
    assert!(
        projection
            .routes
            .iter()
            .any(|route| route.status == "retired"),
        "no retired route in the projection, so the retirement arm is unproven"
    );
    // Stable order, so a regeneration is a real diff and not a reshuffle.
    let mut sorted: Vec<&str> = projection
        .routes
        .iter()
        .map(|route| route.selector.as_str())
        .collect();
    let original = sorted.clone();
    sorted.sort_unstable();
    assert_eq!(
        original, sorted,
        "projection rows are not in selector order"
    );
}

/// The projection reports the resolver's own answer, including its refusal.
///
/// Falsifier: make `build_selector_routes` mark a retired model `ok` and this
/// fails, because the fixture's retirement is declared in the catalog.
#[test]
fn a_retired_selector_is_recorded_as_retired_with_its_successor() {
    let catalog = crate::model_catalog::model_catalog_test_fixtures::fixture_catalog(
        &json!({
            "providers": [
                { "id": "fixture", "classification": "hosted", "auth": { "required": false, "env": [] } }
            ],
            "models": [
                { "id": "current-model", "provider": "fixture" },
                {
                    "id": "old-model",
                    "provider": "fixture",
                    "deprecation": { "status": "deprecated", "superseded_by": "current-model" }
                }
            ],
            "aliases": [],
            "qc_defaults": {}
        })
        .to_string(),
    )
    .unwrap();

    let projection = build_selector_routes(&catalog);
    let old = projection
        .routes
        .iter()
        .find(|route| route.selector == "old-model")
        .expect("retired model is still projected");

    assert_eq!(old.status, "retired");
    assert_eq!(old.provider, "fixture");
    assert_eq!(old.model_id, "old-model");
    assert_eq!(old.superseded_by.as_deref(), Some("current-model"));

    let current = projection
        .routes
        .iter()
        .find(|route| route.selector == "current-model")
        .expect("live model is projected");
    assert_eq!(current.status, "ok");
    assert_eq!(current.superseded_by, None);
}
