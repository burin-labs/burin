import Foundation
import BurinCore

/// Runs live-provider preparation only when the turn consumes live supply.
///
/// The agent loop calls this module at the existing preparation and preflight
/// boundaries. Fixture-backed turns still traverse readiness, Harn, and the
/// host, but cannot accidentally start or probe a local model runtime.
struct ProviderTurnGate {
    struct LiveOperations: Sendable {
        let prepareLocalModel: @MainActor @Sendable (Date) async -> Void
        let observeOllama: @Sendable (String, String) async -> OllamaPreflight.Observation
        let preflightProvider: @MainActor @Sendable (HarnLLMEnvironment.Route, OllamaPreflight.ObservedRoute?) async -> String?
    }

    let modelSource: HarnLLMEnvironment.ModelSource
    let live: LiveOperations

    @MainActor
    func prepareLocalModel(startTime: Date) async {
        guard modelSource.requiresLiveProvider else { return }
        await live.prepareLocalModel(startTime)
    }

    @MainActor
    func preflightProvider(
        route: HarnLLMEnvironment.Route,
        environment: [String: String],
        readiness: @MainActor (OllamaPreflight.ObservedRoute?) async -> String?
    ) async -> String? {
        let observed: OllamaPreflight.ObservedRoute?
        if modelSource.requiresLiveProvider, route.supply == .local, route.catalogProvider == "ollama" {
            let baseURL = OllamaRuntimeSettings.resolvedBaseURL(environment: environment)
            observed = await OllamaPreflight.ObservedRoute(
                modelID: route.modelID, baseURL: baseURL,
                outcome: live.observeOllama(route.modelID, baseURL)
            )
        } else {
            observed = nil
        }
        if let blocked = await readiness(observed) { return blocked }
        guard modelSource.requiresLiveProvider else { return nil }
        return await live.preflightProvider(route, observed)
    }
}
