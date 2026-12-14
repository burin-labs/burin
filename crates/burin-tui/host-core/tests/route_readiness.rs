use burin_host_core::route_readiness::{RouteFacts, RouteProbe, RouteReadinessState};
use burin_host_core::HostCoreCatalog;

fn catalog() -> HostCoreCatalog {
    HostCoreCatalog::new(
        include_str!(
            "../../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"
        )
        .into(),
    )
    .unwrap()
}

fn facts(probe: RouteProbe) -> RouteFacts {
    RouteFacts {
        provider: "ollama".into(),
        model_id: "unused-local-model".into(),
        automatic: true,
        local_probe: probe,
        keyed_providers: vec!["openai".into()],
    }
}

#[test]
fn unreachable_automatic_local_route_suggests_the_keyed_catalog_default() {
    let catalog = catalog();
    let result = catalog.route_readiness(facts(RouteProbe::Unavailable));
    assert_eq!(result.state, RouteReadinessState::Unavailable);
    assert_eq!(
        result.suggestion,
        catalog.default_model_for_provider("openai")
    );
    assert!(result.suggestion.is_some());
}

#[test]
fn unknown_or_ready_routes_do_not_offer_a_switch() {
    let catalog = catalog();
    for (probe, expected) in [
        (RouteProbe::Unknown, RouteReadinessState::Unknown),
        (RouteProbe::Available, RouteReadinessState::Ready),
    ] {
        let result = catalog.route_readiness(facts(probe));
        assert_eq!(result.state, expected);
        assert_eq!(result.suggestion, None);
    }
    let mut explicit = facts(RouteProbe::Unavailable);
    explicit.automatic = false;
    assert_eq!(catalog.route_readiness(explicit).suggestion, None);
}

#[test]
fn hosted_readiness_uses_only_real_keyed_providers() {
    let catalog = catalog();
    let mut input = facts(RouteProbe::Unavailable);
    input.provider = "openai".into();
    assert_eq!(
        catalog.route_readiness(input.clone()).state,
        RouteReadinessState::Ready
    );
    input.keyed_providers.clear();
    assert_eq!(
        catalog.route_readiness(input).state,
        RouteReadinessState::Unavailable
    );
    let mut no_real_key = facts(RouteProbe::Unavailable);
    no_real_key.keyed_providers = vec!["missing-provider".into(), "ollama".into()];
    assert_eq!(catalog.route_readiness(no_real_key).suggestion, None);
}

#[test]
fn unavailable_automatic_hosted_route_offers_another_keyed_default() {
    let catalog = catalog();
    let mut input = facts(RouteProbe::Unknown);
    input.provider = "fireworks".into();
    let result = catalog.route_readiness(input.clone());
    assert_eq!(result.state, RouteReadinessState::Unavailable);
    assert_eq!(
        result.suggestion,
        catalog.default_model_for_provider("openai")
    );
    input.automatic = false;
    assert_eq!(catalog.route_readiness(input).suggestion, None);
}
