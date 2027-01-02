import Foundation

extension HarnVMBridge {
    func refreshProviderRegistryFromRuntime() async throws {
        do {
            let data = try await providerCatalogData()
            try ProviderRegistry.shared.refresh(catalogJSON: data)
        } catch {
            switch error {
            case HarnVMError.rpcError, HarnVMError.encodingFailed,
                 is DecodingError, is EncodingError, is ProviderRegistry.RefreshError:
                writeToStandardError("[harn-vm] provider catalog refresh skipped: \(error.localizedDescription)\n")
            default:
                throw error
            }
        }
    }

    /// Read the effective catalog without creating a session or model prompt.
    /// The pipeline and mode select the same staged package, manifest overlays
    /// and runtime profile as execution. The bridge closes after fetching the
    /// artifact; model turns use separate bridges with admitted credentials.
    public func initializeProviderCatalog(
        pipelinePath: String,
        agentMode: String? = nil
    ) async throws -> Data {
        let ownsProcess = MutexBox(initialState: false)
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                _ = try await launchCatalogProcess(
                    args: launcher.acpArguments(pipelinePath: pipelinePath, mode: agentMode)
                )
                ownsProcess.withLock { $0 = true }
                try Task.checkCancellation()
                try await initializeAgent()
                let data = try await providerCatalogData()
                try Task.checkCancellation()
                close()
                _ = await waitForExit(timeout: 4)
                try Task.checkCancellation()
                return data
            } catch {
                // A second caller does not own the already-running process.
                if case HarnVMError.processAlreadyStarted = error { throw error }
                if ownsProcess.withLock({ $0 }) {
                    close()
                    _ = await waitForExit(timeout: 4)
                }
                if Task.isCancelled { throw HarnVMError.cancelled }
                throw error
            }
        } onCancel: {
            if ownsProcess.withLock({ $0 }) { self.close() }
        }
    }

    func providerCatalogData() async throws -> Data {
        let catalog = try await sendRequest(
            method: HarnProtocolConstants.harnProviderCatalogMethod,
            params: .object([:])
        )
        guard let object = catalog.objectValue else { throw HarnVMError.encodingFailed }
        let encoder = JSONEncoder()
        // The registry compares lists, so the same list has to read the same.
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(ACPValue.object(object))
    }

    enum LaunchPurpose: Sendable, Equatable { case agent, catalog }

    /// Cold catalog staging must not block a UI executor. Model startup keeps
    /// its existing scheduling through the same synchronous launch owner.
    private func launchCatalogProcess(args: [String]) async throws -> HarnSessionEnvironmentPolicy {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    try self.launchProcessSynchronously(args: args, purpose: .catalog)
                })
            }
        }
    }
}
