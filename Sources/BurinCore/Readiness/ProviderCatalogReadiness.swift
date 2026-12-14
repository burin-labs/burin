//
//  ProviderCatalogReadiness.swift
//  BurinCore
//
//  Blocks a turn when the bundled provider catalog never became a registry.
//  The loader records the failure; this check is what presents a remedy
//  instead of letting the first model access trap the process.
//

import Foundation

public struct ProviderCatalogReadiness: ReadinessCheck, Sendable {
    private let loadError: @Sendable () -> ProviderRegistry.CatalogLoadError?

    public init(loadError: @escaping @Sendable () -> ProviderRegistry.CatalogLoadError? = {
        ProviderRegistry.shared.catalogLoadError
    }) {
        self.loadError = loadError
    }

    public var id: ReadinessCheckID { .providerCatalog }

    public func evaluate() async -> ReadinessOutcome {
        guard let error = loadError() else { return .ok }
        return .blocked(
            ReadinessBlocker(
                cause: .providerCatalogUnavailable,
                summary: "Burin cannot load its model catalog, so no model is available.",
                remedy: HarnPromptFailureNotice.runtimeSetupRemedy,
                diagnostic: error.diagnostic
            )
        )
    }
}
