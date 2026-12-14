//
//  ModelAccessReadiness.swift
//  BurinApp
//
//  Readiness check for the selected model's supply.
//

import Foundation
import BurinCore

/// Answers whether the selected model has a usable supply before a turn asks
/// for one.
///
/// The route projection this reads is the same decision execution makes, and it
/// already knew the answer — `HarnLLMEnvironment.route` reports `.unavailable`
/// when no provider credential can serve the selection. Until now only the model picker's status pill consumed it, so
/// a user with no key for the selected provider learned it by spending a turn
/// and reading a provider error.
///
/// This check never stages a credential and never reaches the keyring: it
/// consumes the read-only projection and reports what it found.
struct ModelAccessReadiness: ReadinessCheck {
    /// Injected so tests can pin the presented wording against a chosen route
    /// without a configured machine behind them.
    let routeProjection: @MainActor @Sendable () -> HarnLLMEnvironment.Route
    let projectRoot: String?
    let localObservation: OllamaPreflight.ObservedRoute?

    init(
        projectRoot: String? = nil,
        routeProjection: (@MainActor @Sendable () -> HarnLLMEnvironment.Route)? = nil,
        localObservation: OllamaPreflight.ObservedRoute? = nil
    ) {
        self.routeProjection = routeProjection ?? { HarnLLMEnvironment.route() }
        self.projectRoot = projectRoot
        self.localObservation = localObservation
    }

    var id: ReadinessCheckID { .modelAccess }

    func evaluate() async -> ReadinessOutcome {
        let route = await MainActor.run { routeProjection() }
        if route.supply == .fixture { return .ok }
        let probe: ProviderRegistry.RouteProbe
        if route.supply == .local && route.catalogProvider == "ollama",
           let localObservation, localObservation.modelID == route.modelID {
            probe = localObservation.outcome.routeProbe
        } else {
            probe = .unknown
        }
        let (facts, configuredProviders) = await MainActor.run {
            let configuredProviders = HarnLLMEnvironment.configuredHostedProviderIDs(projectRoot: projectRoot)
            var keys = configuredProviders
            if route.supply == .direct && !keys.contains(route.catalogProvider) {
                keys.append(route.catalogProvider)
            }
            if route.supply == .unavailable { keys.removeAll { $0 == route.catalogProvider } }
            let facts = ProviderRegistry.RouteFacts(
                provider: route.catalogProvider, modelId: route.modelID,
                automatic: ModelRegistry.shared.selectionPreference == .automatic,
                localProbe: probe, keyedProviders: keys
            )
            return (facts, configuredProviders)
        }
        let readiness: ProviderRegistry.RouteReadiness
        do {
            try await ProviderRegistry.shared.prepareDefaultSelection()
            readiness = try await ProviderRegistry.shared.routeReadiness(facts: facts)
        } catch {
            return .blocked(ReadinessBlocker(
                cause: .providerCatalogUnavailable,
                summary: String(localized: "The model catalog is not ready."),
                remedy: String(localized: "Restart Burin or check the model settings.")
            ))
        }
        guard readiness.state == .unavailable else { return .ok }
        let action = readiness.suggestion.map {
            ReadinessAction.selectModel(
                provider: $0.provider, modelID: $0.modelID,
                configuredProviders: configuredProviders
            )
        }
        if route.supply == .local {
            return .blocked(ReadinessBlocker(
                cause: .modelSupplyUnavailable,
                summary: String(localized: "Local model unavailable."),
                remedy: String(localized: "Choose a model to continue."),
                diagnostic: "route supply=\(route.supply.rawValue) provider=\(route.catalogProvider) model=\(route.modelID)",
                action: action ?? .openSample
            ))
        }
        return .blocked(
            ReadinessBlocker(
                cause: .modelSupplyUnavailable,
                summary: action == nil
                    ? String(localized: "\(displayModel(route)) needs a provider key before a turn can start.")
                    : String(localized: "The automatic model is unavailable."),
                remedy: String(localized: "Add your \(displayProvider(route)) API key in \(L10n.Settings.modelsAndKeys), or choose another model."),
                diagnostic: "route supply=\(route.supply.rawValue) "
                    + "provider=\(route.catalogProvider) model=\(route.modelID)",
                action: action
            )
        )
    }

    private func displayModel(_ route: HarnLLMEnvironment.Route) -> String {
        guard !route.modelID.isEmpty else { return String(localized: "The selected model") }
        return ProviderRegistry.shared.modelEntry(id: route.modelID, provider: route.catalogProvider)?.displayName
            ?? String(localized: "The selected model")
    }

    private func displayProvider(_ route: HarnLLMEnvironment.Route) -> String {
        ProviderRegistry.shared.provider(named: route.catalogProvider)?.displayName ?? String(localized: "provider")
    }
}
