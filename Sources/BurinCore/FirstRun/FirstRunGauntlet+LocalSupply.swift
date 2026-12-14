import Foundation

/// A projection of `harn provider ready --json`; Harn owns endpoint probing and parsing.
struct FirstRunGauntletLocalReadiness: Decodable {
    let provider: String
    let ok: Bool
    let status: String
    let servedModels: [String]

    enum CodingKeys: String, SnakeCaseCodingKey { case provider, ok, status, servedModels }
}

extension FirstRunGauntlet {
    /// Only an explicitly selected, catalogued keyless local route can run for free.
    func keylessLocalProvider(
        registry: ProviderRegistry = .shared
    ) -> ProviderRegistry.Provider? {
        guard let requested = options.provider?.trimmingCharacters(in: .whitespacesAndNewlines),
              let provider = registry.provider(named: requested),
              provider.classification == "local", !provider.requiresAPIKey else { return nil }
        return provider
    }

    var liveProviderSmokeRequested: Bool {
        options.includeLiveProviderSmoke || keylessLocalProvider() != nil
    }

    /// Preserve the selected provider and require the chosen model to be observed as served.
    static func installedLocalModel(
        provider: String,
        readiness: FirstRunGauntletLocalReadiness,
        registry: ProviderRegistry
    ) async throws -> ProviderRegistry.ResolvedModel? {
        guard readiness.ok, readiness.status == "ok", readiness.provider == provider,
              !readiness.servedModels.isEmpty else { return nil }
        let inventory = ProviderRegistry.LocalModelInventory([provider: readiness.servedModels])
        let identity = registry.defaultSelectionIdentity
        if let preferred = try await registry.defaultModel(for: .local, localInventory: inventory),
           preferred.provider == provider,
           try await registry.contains(provider: provider, modelID: preferred.modelID, localInventory: inventory) == true {
            guard identity == registry.defaultSelectionIdentity else {
                throw ProviderRegistry.DefaultSelectionError.catalogChanged
            }
            return preferred
        }
        guard identity == registry.defaultSelectionIdentity else {
            throw ProviderRegistry.DefaultSelectionError.catalogChanged
        }
        return try await registry.installedDefaultModel(provider: provider, localInventory: inventory)
    }
}
