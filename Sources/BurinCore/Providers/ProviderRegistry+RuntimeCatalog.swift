import Foundation

extension ProviderRegistry {
    public enum RuntimeCatalogError: Error, LocalizedError, Sendable {
        case runtimeUnavailable
        case pipelineUnavailable

        public var errorDescription: String? {
            switch self {
            case .runtimeUnavailable: return "Burin could not find its installed runtime to load models."
            case .pipelineUnavailable: return "Burin could not find its bundled model catalog pipeline."
            }
        }
    }

    /// One credential-free initialization per catalog, shared by cold native
    /// and first-run callers. Selection never starts a model session.
    public func prepareDefaultSelection(
        config: HarnVMConfig = HarnVMConfig(timeoutSeconds: 15),
        pipelinePath: String? = nil,
        agentMode: String? = "auto"
    ) async throws {
        let pending = storage.withLock { current -> Task<Void, Error>? in
            if current.defaultSelectionPolicy != nil { return nil }
            if let pending = current.catalogInitialization { return pending }
            let pending = Task {
                do {
                    guard let launcher = HarnVMBridge.findRuntimeLauncher(config: config) else {
                        throw RuntimeCatalogError.runtimeUnavailable
                    }
                    guard let pipeline = pipelinePath ?? HarnVMBridge.resolvePipeline(
                        named: "mode/auto", projectRoot: "", workspaceTrust: .untrusted
                    ) else {
                        throw RuntimeCatalogError.pipelineUnavailable
                    }
                    let turn = HarnAgentTurn(launcher: launcher, config: config)
                    let data = try await turn.bridge.initializeProviderCatalog(
                        pipelinePath: pipeline, agentMode: agentMode
                    )
                    let refreshed = try Self.effectiveStorage(catalogJSON: data)
                    // A real turn may have supplied a newer catalog while
                    // cold initialization was waiting for transport.
                    self.installEffectiveStorage(refreshed, onlyIfUninitialized: true)
                } catch {
                    self.storage.withLock { $0.catalogInitialization = nil }
                    throw error
                }
            }
            current.catalogInitialization = pending
            return pending
        }
        if let pending { try await sharedTaskValue(of: pending) }
        try Task.checkCancellation()
    }
}
