use std::path::Path;

use super::model_catalog_selector::resolve_from_catalog_allowing_retired;
use super::*;

#[test]
fn generated_catalog_preserves_harn_strict_tool_routes() {
    let _environment =
        crate::test_env::EnvGuard::new(&[crate::workspace_authority::WORKSPACE_AUTHORITY_ENV]);
    let repo_root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .canonicalize()
        .expect("repo root");
    let catalog = ProviderCatalog::load_for_project(&repo_root.to_string_lossy())
        .expect("generated provider catalog loads");

    let devstral = catalog
        .models
        .iter()
        .find(|model| model.provider == "ollama" && model.id == "devstral-small-2:24b")
        .expect("Devstral route is cataloged");
    let devstral_tools = &devstral.tool_support;
    assert!(!devstral_tools.native);
    assert_eq!(devstral_tools.preferred_format.as_deref(), Some("json"));
    assert_eq!(devstral_tools.parity.as_deref(), Some("text_only"));
    assert!(
        !catalog
            .aliases
            .iter()
            .any(|alias| alias.name == "ollama-devstral-small-2-native"),
        "Devstral native opt-in alias must not bypass Harn's text-only route"
    );
    let devstral_resolved = resolve_from_catalog(&catalog, "devstral-small-2")
        .expect("Devstral alias resolves from generated catalog");
    assert_eq!(devstral_resolved.tool_format.as_deref(), Some("json"));

    for (aliases, expected_format, contract) in [
        (
            &["or-gpt-oss-120b"][..],
            "text",
            "catalog-selected text tool route",
        ),
        (
            &["fw-qwen3.6-plus", "cb-gpt-oss-120b", "groq-gpt-oss-120b"][..],
            "native",
            "catalog-selected native tool route",
        ),
        (
            &["di-gpt-oss-120b", "sn-gpt-oss-120b"][..],
            "text",
            "inherited Harn text tool route",
        ),
    ] {
        for alias in aliases {
            let resolved = resolve_from_catalog(&catalog, alias)
                .unwrap_or_else(|_| panic!("{alias} resolves from generated catalog"));
            assert_eq!(
                resolved.tool_format.as_deref(),
                Some(expected_format),
                "{alias} must keep the {contract}"
            );
        }
    }

    for alias in [
        "vercel-gpt-5.4-nano",
        "vercel-claude-haiku-4.5",
        "vercel-gemini-3.1-flash-lite",
    ] {
        // Tool metadata survives retirement so restored history keeps its route.
        // New-run refusal is verified separately by the retirement regressions.
        let resolved = resolve_from_catalog_allowing_retired(&catalog, alias)
            .unwrap_or_else(|_| panic!("{alias} resolves from generated catalog"));
        assert_eq!(resolved.provider, "vercel_ai_gateway", "{alias}");
        assert_eq!(
            resolved.tool_format.as_deref(),
            Some("native"),
            "{alias} keeps Harn's measured default while text/json remain explicit overrides"
        );
    }
}

/// A credential held only for a credential-chain provider (Bedrock declares
/// its AWS names under `credential_env`, none under `env`) is a hosted route,
/// so first run asks where requests may run; with nothing held, it is not.
#[test]
fn a_credential_chain_only_provider_counts_as_a_hosted_route() {
    let _environment =
        crate::test_env::EnvGuard::new(&[crate::workspace_authority::WORKSPACE_AUTHORITY_ENV]);
    struct Holds(&'static str);
    impl provider_env::DurableCredentialSource for Holds {
        fn credential(&self, account: &str) -> Result<Option<String>, String> {
            Ok((account == self.0).then(|| "held".to_string()))
        }
    }
    let repo_root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .canonicalize()
        .expect("repo root");
    let catalog =
        ProviderCatalog::load_for_project(&repo_root.to_string_lossy()).expect("catalog loads");
    let bedrock = catalog
        .providers
        .iter()
        .find(|provider| provider.id == "bedrock")
        .expect("Bedrock is cataloged");
    assert!(bedrock.auth.env.is_empty() && !bedrock.auth.credential_env.is_empty());

    // No ambient key may answer for the store: no shell variable, no `.env`.
    let mut keys: Vec<String> = [
        "BURIN_TUI_CONFIG_DIR",
        "BURIN_EVAL_ENV_FILE",
        "BURIN_EVAL_DOTENV_PATH",
        "HARN_PROJECT_ROOT",
    ]
    .iter()
    .map(|key| key.to_string())
    .collect();
    for set in burin_host_core::first_run::hosted_credential_sets(&catalog.providers) {
        keys.extend(set.names);
    }
    let key_refs: Vec<&str> = keys.iter().map(String::as_str).collect();
    let guard = crate::test_env::EnvGuard::new(&key_refs);
    let empty = tempfile::tempdir().unwrap();
    guard.set("BURIN_TUI_CONFIG_DIR", empty.path());
    let project = empty.path().to_string_lossy();

    assert!(hosted_credential_available(
        &project,
        &catalog,
        Some(&Holds("bedrock"))
    ));
    assert!(!hosted_credential_available(
        &project,
        &catalog,
        Some(&Holds("nobody"))
    ));
}
