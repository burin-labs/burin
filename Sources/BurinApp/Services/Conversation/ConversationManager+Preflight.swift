//
//  ConversationManager+Preflight.swift
//  burin
//
//  Provider preflight checks (Ollama, llama-server) used before agent loop start.
//

import Foundation
import BurinCore
import os

/// A local runtime's own probe output goes here, never to the reader.
private let preflightLog = Logger(subsystem: "com.burin.code", category: "Preflight")

struct OllamaPreflightClient: Sendable {
    let observe: @Sendable (_ modelID: String, _ baseURL: String) async -> OllamaPreflight.Observation
    let preloadModel: @Sendable (_ modelID: String, _ baseURL: String) async -> Void

    static let live = OllamaPreflightClient(
        observe: { modelID, baseURL in await OllamaPreflight.observe(model: modelID, baseURL: baseURL) },
        preloadModel: { modelID, baseURL in await OllamaPreflight.preloadModel(model: modelID, baseURL: baseURL) }
    )
}

extension ConversationManager {
    /// Consume this turn's observation and start warmup without blocking VM spawn.
    func preflightOllama(_ observed: OllamaPreflight.ObservedRoute) -> String? {
        if let problem = observed.outcome.problem {
            preflightLog.error("ollama preflight: \(problem.diagnostic, privacy: .public)")
            return LocalRuntimeNotice.message(for: problem)
        }
        let name = ModelRegistry.shared.model(id: observed.modelID, provider: .ollama)?.name ?? observed.modelID
        let loadMsg = "Warming \(name) in the background..."
        tree.append(entry: ChatEntry(kind: .pipelinePhase, text: loadMsg), parentId: nil)
        startOllamaWarmup(observed)
        return nil
    }

    private func startOllamaWarmup(_ observed: OllamaPreflight.ObservedRoute) {
        let client = ollamaPreflightClient
        Task.detached(priority: .utility) {
            await client.preloadModel(observed.modelID, observed.baseURL)
        }
    }

    /// Check llama-server is reachable and serving the selected alias, and
    /// start it first when the person opted in with `BURIN_AUTO_START_LLAMACPP=1`.
    /// llama-server preloads the model at process start, so there is no
    /// separate preload step.
    func preflightLlamacpp(modelID: String) async -> String? {
        let baseURL = ProcessInfo.processInfo.environment["LLAMACPP_BASE_URL"]
            ?? LlamaServerPreflight.defaultBaseURL
        let repoRoot = projectRoot.isEmpty ? nil : projectRoot
        if LlamaServerPreflight.shouldAutoStart(), repoRoot != nil {
            agentProgress = AgentProgress(
                currentStep: 0, description: "Starting local model server...",
                startTime: agentProgress?.startTime ?? Date()
            )
        }
        guard let problem = await LlamaServerPreflight.preflight(
            model: modelID,
            baseURL: baseURL,
            repoRoot: repoRoot
        ) else {
            return nil
        }
        preflightLog.error("llama-server preflight: \(problem.diagnostic, privacy: .public)")
        return LocalRuntimeNotice.message(for: problem)
    }

    func preflightProviderError(
        route: HarnLLMEnvironment.Route,
        observed: OllamaPreflight.ObservedRoute?
    ) async -> String? {
        if route.supply == .local, route.catalogProvider == "ollama" {
            guard let observed, observed.modelID == route.modelID else {
                return LocalRuntimeNotice.message(for: .notRunning(
                    kind: .ollama, diagnostic: "Ollama turn observation does not match the selected route"
                ))
            }
            return preflightOllama(observed)
        }
        return route.catalogProvider == "llamacpp" ? await preflightLlamacpp(modelID: route.modelID) : nil
    }
}
