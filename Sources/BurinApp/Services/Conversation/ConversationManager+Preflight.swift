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
    /// Zero-setup local model Burin degrades to when the preferred
    /// llama.cpp route (qwen3.6) is selected but llama-server cannot be
    /// reached or auto-started. Matches the `ollama` entry in the provider
    /// catalog's `qc_defaults`.
    static let localFallbackModelId = "devstral-small-2:24b"

    /// Resolve the effective local model before the turn is wired.
    ///
    /// llama.cpp-backed qwen3.6 is the preferred local route, but it needs a
    /// running llama-server. When the selected model is a llama.cpp model and
    /// the server is unreachable, `LlamaServerPreflight` starts it only when
    /// the user opted in with `BURIN_AUTO_START_LLAMACPP=1`; otherwise the
    /// panel banner offers a "Start local server" action. If the server still
    /// cannot be reached — llama-server or the GGUF is missing — degrade to
    /// the zero-setup Ollama default so the turn still runs instead of failing.
    ///
    /// Best-effort: this never reports an error itself. If it keeps the
    /// llama.cpp model (server ready, or no fallback available), the
    /// authoritative `preflightProviderError` gate runs afterward and surfaces
    /// any remaining blocker through the normal failure path.
    func prepareLocalModel(startTime: Date) async {
        let registry = ModelRegistry.shared
        let model = registry.selectedModel
        guard model.provider == .llamacpp else { return }

        let baseURL = ProcessInfo.processInfo.environment["LLAMACPP_BASE_URL"]
            ?? LlamaServerPreflight.defaultBaseURL
        let repoRoot = projectRoot.isEmpty ? nil : projectRoot

        if LlamaServerPreflight.shouldAutoStart(), repoRoot != nil {
            agentProgress = AgentProgress(
                currentStep: 0,
                description: "Starting local model server...",
                startTime: startTime
            )
        }

        let blocker = await LlamaServerPreflight.preflight(
            model: model.id,
            baseURL: baseURL,
            repoRoot: repoRoot
        )
        // Server is ready (possibly just auto-started) — keep qwen3.6.
        guard blocker != nil else { return }

        // Unreachable and unstartable. Degrade to the zero-setup default so
        // the user still gets a working agent; keep llama.cpp selected (and
        // let the final gate report it) only if no fallback is available.
        guard let fallback = registry.model(
            id: ConversationManager.localFallbackModelId,
            provider: .ollama
        ) else {
            return
        }
        // `selectionFallbackReason` is rendered as the model picker's subtitle,
        // so it gets the product sentence; the probe's own wording is logged.
        if let blocker {
            preflightLog.error("local runtime unavailable: \(blocker.diagnostic, privacy: .public)")
        }
        let fallbackReason = L10n.LLMPanelExt.localRuntimeFallback(model.name, fallback.name)
        registry.applyFallback(fallback, reason: fallbackReason)
        updateProviderInfo()
        tree.append(
            entry: ChatEntry(
                kind: .pipelinePhase,
                text: L10n.LLMPanelExt.localRuntimeFallbackNotice(model.name, fallback.name)
            ),
            parentId: nil
        )
    }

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

    /// Check llama-server is reachable and serving the selected alias.
    /// llama-server preloads the model at process start, so there is no
    /// separate preload step — we only validate reachability here.
    func preflightLlamacpp(modelID: String) async -> String? {
        let baseURL = ProcessInfo.processInfo.environment["LLAMACPP_BASE_URL"]
            ?? LlamaServerPreflight.defaultBaseURL
        let repoRoot = projectRoot.isEmpty ? nil : projectRoot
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
