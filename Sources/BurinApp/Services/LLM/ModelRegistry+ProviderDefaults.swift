import BurinCore

/// Each provider's catalog default, owned by the host core. Switching provider
/// lands here, never on catalog order, which lists retired snapshots first.
extension ModelRegistry {
    /// The prior model when it already belongs to `provider` and is not
    /// retired, else that provider's catalog default.
    func providerDefault(for provider: LLMProviderType, prior: LLMModel) -> LLMModel? {
        if prior.provider == provider, retirementRefusal(for: prior) == nil { return prior }
        return providerDefaults[provider].flatMap { retirementRefusal(for: $0) == nil ? $0 : nil }
    }

    func readProviderDefaults(from registry: ProviderRegistry) async throws -> [LLMProviderType: LLMModel] {
        var defaults: [LLMProviderType: LLMModel] = [:]
        for provider in Set(builtInModels.map(\.provider)) {
            guard let route = try await registry.providerDefaultModel(provider: provider.harnName),
                  let routed = LLMProviderType.fromRegistryName(route.provider),
                  let model = builtInModels.first(where: { $0.id == route.modelID && $0.provider == routed })
            else { continue }
            defaults[provider] = model
        }
        return defaults
    }

    /// The host core's verdict on the selected local model, plus whether it is
    /// the catalog's recommended local model.
    func localMembership(
        of selected: LLMModel,
        installed: Bool,
        local: ProviderRegistry.ResolvedModel?,
        recommended: ProviderRegistry.ResolvedModel?
    ) -> SelectedLocalModelStatus.Membership {
        if installed, let recommended,
           recommended.provider == selected.provider.harnName,
           recommended.modelID != selected.id {
            return .installedBelowRecommended(recommended: recommended.modelID)
        }
        if installed { return .installed }
        if installedLocalModel != nil { return .missing }
        return .noSupportedInstalled(recommended: local?.modelID ?? selected.id)
    }
}
