//! Selector-grammar and credential-reroute controls for the provider catalog.
//!
//! These sit beside `model_catalog.rs` rather than inside it because the file
//! is at its length cap, and because they are one coherent story: which model
//! a selector names, and which route serves it.

use std::path::Path;

use serde_json::json;

use super::*;
use crate::test_env::EnvGuard;

fn write_catalog(root: &Path, catalog: &ProviderCatalog) {
    crate::workspace_trust::declare_trusted_for_run(&root.to_string_lossy());
    let path = crate::paths::project_provider_catalog_path(root);
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(&path, serde_json::to_string(catalog).unwrap()).unwrap();
}

#[test]
fn serverless_retirement_does_not_retire_a_dedicated_fireworks_deployment() {
    for base in [
        "accounts/fireworks/models/gpt-oss-120b",
        "accounts/fireworks/models/inkling",
        "accounts/fireworks/models/nemotron-lightning-3p5-30b-a3b",
    ] {
        let catalog = crate::model_catalog::model_catalog_test_fixtures::fixture_catalog(
            &json!({
                "providers": [{"id": "fireworks", "classification": "hosted"}],
                "models": [{
                    "id": base,
                    "provider": "fireworks",
                    "deprecation": {"status": "deprecated", "sunset_date": "2026-11-07"}
                }]
            })
            .to_string(),
        )
        .unwrap();
        assert!(matches!(
            resolve_from_catalog(&catalog, &format!("fireworks:{base}")),
            Err(ResolveError::RetiredModel { .. })
        ));
        let dedicated = format!("{base}#accounts/example/deployments/dedicated");
        let resolved = resolve_from_catalog(&catalog, &format!("fireworks:{dedicated}"))
            .expect("explicit dedicated route is distinct from the retired serverless row");
        assert_eq!(resolved.provider, "fireworks");
        assert_eq!(resolved.model_id, dedicated);
    }
}

/// The catalog rows the equivalence reroute depends on, in the shape the
/// real bundled catalog uses: one model reached over two provider routes,
/// each row carrying the shared `logical_model`, plus a slash-named alias.
fn equivalence_catalog() -> ProviderCatalog {
    crate::model_catalog::model_catalog_test_fixtures::fixture_catalog(
        &json!({
            "providers": [
                {
                    "id": "direct",
                    "classification": "hosted",
                    "auth": { "required": true, "env": ["BURIN_TEST_DIRECT_API_KEY"] }
                },
                {
                    "id": "proxy",
                    "classification": "hosted",
                    "auth": { "required": true, "env": ["BURIN_TEST_PROXY_API_KEY"] }
                }
            ],
            "models": [
                {
                    "id": "luna",
                    "provider": "direct",
                    "aliases": ["direct/small"],
                    "logical_model": "luna"
                },
                {
                    "id": "direct/luna",
                    "provider": "proxy",
                    "logical_model": "luna",
                    "served_variant": "proxy"
                },
                {
                    "id": "direct/luna-pro",
                    "provider": "proxy",
                    "logical_model": "luna",
                    "served_variant": "proxy_pro"
                }
            ],
            "aliases": [
                { "name": "direct/small", "model_id": "luna", "provider": "direct" }
            ]
        })
        .to_string(),
    )
    .unwrap()
}

#[test]
fn catalog_model_identity_outranks_a_provider_shaped_prefix() {
    let catalog = equivalence_catalog();
    let routed = resolve_from_catalog(&catalog, "direct/luna").unwrap();
    assert_eq!(
        (routed.provider.as_str(), routed.model_id.as_str()),
        ("proxy", "direct/luna")
    );

    let direct = resolve_from_catalog(&catalog, "direct:luna").unwrap();
    assert_eq!(
        (direct.provider.as_str(), direct.model_id.as_str()),
        ("direct", "luna")
    );
    let bare = resolve_from_catalog(&catalog, "luna").unwrap();
    assert_eq!(
        (bare.provider.as_str(), bare.model_id.as_str()),
        ("direct", "luna")
    );
    let alias = resolve_from_catalog(&catalog, "direct/small").unwrap();
    assert_eq!(
        (alias.provider.as_str(), alias.model_id.as_str()),
        ("direct", "luna")
    );

    let same_provider = crate::model_catalog::model_catalog_test_fixtures::fixture_catalog(
        &json!({
            "providers": [{ "id": "direct", "classification": "hosted" }],
            "models": [{ "id": "direct/whole", "provider": "direct" }],
            "aliases": []
        })
        .to_string(),
    )
    .unwrap();
    let whole = resolve_from_catalog(&same_provider, "direct/whole").unwrap();
    assert_eq!(
        (whole.provider.as_str(), whole.model_id.as_str()),
        ("direct", "direct/whole")
    );
}

#[test]
fn provider_qualified_selector_resolves_through_the_named_provider() {
    let catalog = equivalence_catalog();

    // The exact shape that used to reach Ollama: three path segments, the
    // first naming a provider and the rest naming that provider's model id.
    let proxied = resolve_from_catalog(&catalog, "proxy/direct/luna").expect("proxy row");
    assert_eq!(proxied.provider, "proxy");
    assert_eq!(proxied.model_id, "direct/luna");

    let direct = resolve_from_catalog(&catalog, "direct:luna").expect("direct row");
    assert_eq!(direct.provider, "direct");
    assert_eq!(direct.model_id, "luna");

    // A slash-named alias stays an exact selector and is not split.
    let alias = resolve_from_catalog(&catalog, "direct/small").expect("alias");
    assert_eq!(alias.provider, "direct");
    assert_eq!(alias.model_id, "luna");

    for resolved in [&proxied, &direct, &alias] {
        assert_eq!(resolved.logical_model.as_deref(), Some("luna"));
    }
}

#[test]
fn off_catalog_provider_route_preserves_unknown_context_window() {
    let catalog = crate::model_catalog::model_catalog_test_fixtures::fixture_catalog(
        &json!({
            "providers": [
                { "id": "llamacpp", "classification": "local", "auth": { "required": false, "env": [] } }
            ],
            "models": [],
            "aliases": []
        })
        .to_string(),
    )
    .unwrap();

    let resolved = resolve_from_catalog(&catalog, "llamacpp:llama-3.1-8b-instruct")
        .expect("deliberate provider-qualified passthrough");

    assert_eq!(resolved.context_window, None);
    assert_eq!(resolved.effective_context_window(), None);
}

#[test]
fn equivalent_selectors_converge_on_the_one_credentialed_route() {
    // The control the whole grammar exists to satisfy: with only the proxy
    // credential present, every selector naming this model must reach the
    // same wire model over the proxy route. Before the fix, two of the
    // three reached Ollama and the third demanded the absent direct key.
    let _guard = EnvGuard::new(&[
        "BURIN_PROVIDER_CATALOG_PATH",
        "BURIN_PROVIDER_CATALOG",
        "BURIN_TEST_DIRECT_API_KEY",
        "BURIN_TEST_PROXY_API_KEY",
    ]);
    let dir = tempfile::TempDir::new().unwrap();
    write_catalog(dir.path(), &equivalence_catalog());
    let root = dir.path().to_str().unwrap();
    std::env::set_var("BURIN_TEST_PROXY_API_KEY", "sk-proxy");

    for selector in [
        "proxy/direct/luna",
        "direct/luna",
        "direct:luna",
        "direct/small",
    ] {
        let resolved = resolve_model_route(root, Some(selector), None)
            .unwrap_or_else(|error| panic!("{selector} must resolve: {error}"));
        assert_eq!(
            (resolved.provider.as_str(), resolved.model_id.as_str()),
            ("proxy", "direct/luna"),
            "{selector} must reach the credentialed route"
        );
    }

    // The substitution is recorded, never silent.
    let substituted = resolve_model_route(root, Some("direct:luna"), None).unwrap();
    assert_eq!(
        substituted.route_substituted_from.as_deref(),
        Some("direct:luna")
    );
    // The route the selector named needs no substitution.
    let named = resolve_model_route(root, Some("direct/luna"), None).unwrap();
    assert_eq!(named.route_substituted_from, None);
}

#[test]
fn garbage_selector_aborts_instead_of_silently_reaching_a_local_provider() {
    let _guard = EnvGuard::new(&[
        "BURIN_PROVIDER_CATALOG_PATH",
        "BURIN_PROVIDER_CATALOG",
        "BURIN_TEST_PROXY_API_KEY",
    ]);
    let dir = tempfile::TempDir::new().unwrap();
    write_catalog(dir.path(), &equivalence_catalog());
    let root = dir.path().to_str().unwrap();
    std::env::set_var("BURIN_TEST_PROXY_API_KEY", "sk-proxy");

    let err = resolve_model_route(root, Some("not-a-provider/not-a-model"), None)
        .expect_err("a garbage selector must abort");
    assert_eq!(err.code(), "model_selector_unresolved");

    // Falsifier for this whole test: if resolution ever silently routes to
    // the passthrough provider again, this is the assertion that fires.
    assert!(!matches!(
        resolve_from_catalog(&equivalence_catalog(), "not-a-provider/not-a-model"),
        Ok(ref resolved) if resolved.provider == DEFAULT_PASSTHROUGH_PROVIDER
    ));
}

#[test]
fn bundled_catalog_carries_the_equivalence_facts_the_reroute_relies_on() {
    // The fixture tests above prove the rule. This one proves the shipped
    // catalog actually has the shape the rule reads, so a catalog edit that
    // drops `logical_model` from a served route fails here rather than in a
    // paid eval trial.
    let catalog = bundled_catalog();

    // The alias names whichever generation the catalog currently ships; the
    // fact under test is that its direct and proxied routes share one logical
    // model, whatever that model is called.
    let alias = resolve_from_catalog(&catalog, "openai/small").expect("alias");
    assert_eq!(alias.provider, "openai");
    let model = alias.model_id.as_str();

    let proxied = resolve_from_catalog(&catalog, &format!("openrouter/openai/{model}"))
        .expect("openrouter route");
    assert_eq!(proxied.provider, "openrouter");
    assert_eq!(proxied.model_id, format!("openai/{model}"));

    let direct = resolve_from_catalog(&catalog, &format!("openai:{model}")).expect("openai route");
    assert_eq!(direct.provider, "openai");
    assert_eq!(direct.model_id, model);

    let logical = proxied.logical_model.as_deref();
    assert!(logical.is_some_and(|value| !value.is_empty()));
    assert_eq!(direct.logical_model.as_deref(), logical);
    assert_eq!(alias.logical_model.as_deref(), logical);
}

fn bundled_catalog() -> ProviderCatalog {
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.json");
    let raw = std::fs::read_to_string(&path)
        .unwrap_or_else(|error| panic!("read {}: {error}", path.display()));
    ProviderCatalog::from_json_str(&raw).expect("bundled catalog parses")
}

#[test]
fn a_near_miss_hosted_provider_prefix_is_refused_unless_a_runtime_lists_it() {
    let catalog = bundled_catalog();
    let check = |selector: &str, installed: Option<bool>| {
        let resolved = resolve_from_catalog(&catalog, selector).expect("passthrough resolves");
        model_catalog_selector::admit_local_passthrough(&catalog, selector, &resolved, || installed)
    };

    // Not installed, or Ollama not running: refused by name, never sent on.
    for installed in [Some(false), None] {
        let err = check("antropic:claude-sonnet-5-5", installed).expect_err("typo refused");
        assert_eq!(
            err,
            ResolveError::UnknownProvider {
                requested: "antropic:claude-sonnet-5-5".to_string(),
                provider: "antropic".to_string(),
                suggestion: "anthropic".to_string(),
            }
        );
        assert!(
            err.to_string().contains("Did you mean 'anthropic'?"),
            "{err}"
        );
    }
    // The one real Ollama name near a hosted id passes when it is installed.
    assert!(check("mixtral:8x7b", Some(true)).is_ok());

    // Ordinary local tags never probe a runtime.
    for tag in ["qwen3.6:35b", "llama3:8b", "llava:13b", "phi:2.7b", "yi:6b"] {
        let resolved = resolve_from_catalog(&catalog, tag).expect("local tag");
        let outcome =
            model_catalog_selector::admit_local_passthrough(&catalog, tag, &resolved, || {
                panic!("{tag} is not a near miss and must not probe a runtime")
            });
        assert!(outcome.is_ok(), "{tag}");
    }
}
