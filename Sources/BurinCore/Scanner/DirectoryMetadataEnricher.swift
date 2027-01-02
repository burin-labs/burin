//
//  DirectoryMetadataEnricher.swift
//  BurinCore
//
//  Thin coordinator that runs the enrich.harn pipeline via the Rust VM
//  to populate DirectoryMetadataStore with LLM-derived conventions.
//

import Foundation

/// Runs LLM enrichment for a DirectoryMetadataStore via the Harn VM bridge.
public class DirectoryMetadataEnricher {
    private let provider: LLMProviderInfo
    private let projectRoot: String

    public init(provider: LLMProviderInfo, projectRoot: String) {
        self.provider = provider
        self.projectRoot = projectRoot
    }

    /// Cost estimate for enrichment.
    public struct CostEstimate: Sendable {
        public let directories: Int
        public let testDirectories: Int
        public let sourceDirectories: Int
        public let inputTokens: Int
        public let outputTokens: Int
    }

    /// Estimate the cost of enrichment for a scan result.
    /// Counts both test directories and source directories (with >5 files).
    public static func estimateCost(
        scanResult: ScanResult, projectRoot: String
    ) -> CostEstimate {
        var totalInputTokens = 0
        let fm = FileManager.default
        let ignoredPrefixes = Set([".", ".burin", ".harn", ".pytest_cache", "__pycache__",
                                    "node_modules", ".git", ".venv", "venv", ".tox"])

        var testDirFiles: [String: [String]] = [:]
        var sourceDirFiles: [String: [String]] = [:]
        for file in scanResult.files {
            let dir = (file.relativePath as NSString).deletingLastPathComponent
            let dirComponents = dir.components(separatedBy: "/")
            if dirComponents.contains(where: { comp in
                ignoredPrefixes.contains(where: { comp.hasPrefix($0) })
            }) { continue }
            if LanguageConfigRegistry.shared.isTestFile(file.relativePath) {
                testDirFiles[dir, default: []].append(file.relativePath)
            } else {
                sourceDirFiles[dir, default: []].append(file.relativePath)
            }
        }

        // Source dirs with >5 files get enriched
        let enrichableSourceDirs = sourceDirFiles.filter { $0.value.count > 5 }

        func estimateDir(_ files: [String]) -> Int {
            var tokens = 0
            for path in files.prefix(3) {
                let full = (projectRoot as NSString).appendingPathComponent(path)
                if let attrs = try? fm.attributesOfItem(atPath: full),
                   let size = attrs[.size] as? Int {
                    tokens += min(size, 2000) / 4
                }
            }
            return tokens + 200
        }

        for (_, files) in testDirFiles { totalInputTokens += estimateDir(files) }
        for (_, files) in enrichableSourceDirs { totalInputTokens += estimateDir(files) }

        let totalDirs = testDirFiles.count + enrichableSourceDirs.count
        return CostEstimate(
            directories: totalDirs,
            testDirectories: testDirFiles.count,
            sourceDirectories: enrichableSourceDirs.count,
            inputTokens: totalInputTokens,
            outputTokens: totalDirs * 150
        )
    }

    /// Run the enrich.harn pipeline via the Rust VM to populate the store.
    public func enrich(
        store: inout DirectoryMetadataStore, scanResult: ScanResult,
        extraEnvironment: [String: String] = [:]
    ) async {
        // Skip only if enrichment has fully completed (readyState == "enriched" or "skilled")
        let state = store.effectiveReadyState()
        if state == "enriched" || state == "skilled" {
            writeToStandardError("[enrich] Using cached metadata (\(store.entries.count) dirs, state=\(state))\n")
            return
        }

        writeToStandardError("[enrich] Running enrichment pipeline (state=\(state), \(store.entries.count) dirs)\n")

        let ctx = AgentContext(projectRoot: projectRoot, task: "enrich")
        ctx.scanResult = scanResult
        ctx.directoryMetadata = store

        ctx.config = AgentPipelineConfig(selectedModelId: provider.modelId, selectedProvider: provider.harnProviderName)

        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        env.provider = provider
        let del = MinimalAgentDelegate()

        // 1-hour ceiling. Enrichment is `O(directories × LLM_call_time)`,
        // and local providers (Ollama qwen3.5-coding, vLLM gemma4-26b)
        // can take 20–60s per call on consumer hardware. The previous
        // 300s ceiling capped useful work at ~10 dirs against a local
        // model — fine for cloud APIs, useless for offline. The
        // pipeline persists after every dir via host_metadata_save()
        // so a partial run is safe — re-running picks up incrementally.
        var vmEnv = HarnVMBridge.runtimeEnvironment(
            projectRoot: projectRoot,
            baseEnvironment: extraEnvironment
        )
        // Match the enrichment pipeline's `parallel settle … max_concurrent: 4`
        // fan-out on the Ollama server side so concurrent requests
        // actually run concurrently instead of queueing. Only set if
        // the user hasn't explicitly overridden — respecting a custom
        // OLLAMA_NUM_PARALLEL in the shell.
        if vmEnv["OLLAMA_NUM_PARALLEL"] == nil,
           ProcessInfo.processInfo.environment["OLLAMA_NUM_PARALLEL"] == nil {
            vmEnv["OLLAMA_NUM_PARALLEL"] = "4"
        }
        // Same idea, BURIN_HARN_ENRICH_CONCURRENCY defaults to 4 in the
        // pipeline; surface it here so the two stay in sync without
        // the user having to know the variable exists.
        if vmEnv["BURIN_HARN_ENRICH_CONCURRENCY"] == nil {
            vmEnv["BURIN_HARN_ENRICH_CONCURRENCY"] = "4"
        }
        let trustedProject = WorkspaceTrustStore.shared.trustedProject(containing: projectRoot)
        let vmConfig = HarnVMConfig(
            timeoutSeconds: 3600, extraEnvironment: vmEnv, folderIsTrusted: trustedProject == nil ? false : nil
        )
        guard let binaryPath = HarnVMBridge.findHarnBinary(config: vmConfig) else {
            writeToStandardError("[enrich] Harn VM binary not found\n")
            return
        }
        guard let pipelinePath = HarnVMBridge.resolvePipeline(
            named: "infra/enrich", projectRoot: projectRoot, workspaceTrust: trustedProject == nil ? .untrusted : nil
        ) else {
            writeToStandardError("[enrich] enrich.harn pipeline not found\n")
            return
        }

        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date(), workspaceAnchorProjectRoot: projectRoot)
        let turn = HarnAgentTurn(binaryPath: binaryPath, config: vmConfig)
        let vmBridge = turn.bridge
        let resultSettlement = HarnAgentTurn.ResultSettlement()
        let hostCallbacks = HostCallbackRegistry()
        hostCallbacks.register("host.runtime.set_result") { args in
            resultSettlement.capture(.dict(args))
            return .bool(true)
        }
        let input = PermissionPolicyStore(projectRoot: projectRoot).addingPathRules(to: nil)
        hostCallbacks.register("host.runtime.pipeline_input") { _ in input }
        ctx.hostCallbacks = hostCallbacks
        let hostServer = HarnHostServer(
            context: ctx,
            environment: env,
            delegate: del,
            pipelineBridge: bridge
        )
        hostServer.attach(to: vmBridge)

        do {
            let receipt = try await turn.run(.init(
                pipelinePath: pipelinePath,
                task: "enrich",
                projectRoot: projectRoot,
                resultSettlement: resultSettlement
            ), whileTrusted: trustedProject)
            if receipt.hostResult != nil || receipt.completedNaturally {
                writeToStandardError("[enrich] Pipeline completed\n")
            } else {
                writeToStandardError("[enrich] VM exited with code \(receipt.exitCode)\n")
            }
        } catch {
            writeToStandardError("[enrich] Pipeline failed: \(error.localizedDescription)\n")
        }

        // Each phase saved its results. If the last of those saves failed, the caller gets the results unsaved, so
        // that its own save tries again and can report the failure.
        if let enriched = ctx.directoryMetadata, (try? enriched.save(to: projectRoot)) == nil {
            store = enriched
            return
        }
        // Reload: another program may have saved something too.
        MetadataStorage.shared.invalidateCache(for: projectRoot)
        if let refreshed = DirectoryMetadataStore.load(from: projectRoot) {
            store = refreshed
            writeToStandardError("[enrich] Reloaded metadata from disk (\(store.entries.count) dirs)\n")
        } else if let enriched = ctx.directoryMetadata {
            store = enriched
        }
    }

}
