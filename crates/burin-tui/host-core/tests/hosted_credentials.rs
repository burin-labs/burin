use burin_host_core::HostCoreCatalog;

/// The first-run card asks where requests run only when a hosted credential
/// exists, so the names that count must be every credential a hosted provider
/// declares: Bedrock declares only its AWS chain under `credential_env`, and a
/// local provider is never a hosted route.
#[test]
fn hosted_credential_sets_cover_every_declared_name_and_skip_local_providers() {
    let catalog = HostCoreCatalog::new(
        include_str!(
            "../../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"
        )
        .to_string(),
    )
    .unwrap();
    let sets = catalog.hosted_credential_sets();
    let names = |provider: &str| {
        sets.iter()
            .find(|set| set.provider == provider)
            .map(|set| set.names.clone())
    };

    assert_eq!(
        names("anthropic"),
        Some(vec!["ANTHROPIC_API_KEY".to_string()])
    );
    let bedrock = names("bedrock").expect("Bedrock is a hosted route");
    assert!(
        bedrock.contains(&"AWS_ACCESS_KEY_ID".to_string()),
        "{bedrock:?}"
    );
    assert!(
        bedrock.contains(&"AWS_SECRET_ACCESS_KEY".to_string()),
        "{bedrock:?}"
    );
    assert_eq!(
        names("ollama"),
        None,
        "a local provider is not a hosted route"
    );
    for set in &sets {
        let mut unique = set.names.clone();
        unique.sort();
        unique.dedup();
        assert_eq!(
            unique.len(),
            set.names.len(),
            "{} lists a name twice",
            set.provider
        );
    }
}
