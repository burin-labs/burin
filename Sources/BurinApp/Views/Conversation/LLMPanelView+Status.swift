// LLMPanelView+Status.swift
// Provider status, usage, and composer state presentation helpers.

import SwiftUI
import BurinCore
import os

extension LLMPanelView {
    // MARK: - Status Banner

    struct BannerInfo {
        let icon: String
        let message: String
        let color: Color
        /// A single remedy the user can take from the banner itself.
        var action: BannerAction?
    }

    struct BannerAction {
        let title: String
        let perform: () -> Void
    }

    var statusBanner: BannerInfo? {
        let modelSource = runtime.activeTestbenchExecutionPlan?.modelSource
            ?? testbenchRunSettings.settings.mode.modelSource
        guard modelSource.requiresLiveProvider else { return preparedAnswersBanner }
        let model = modelRegistry.selectedModel
        switch model.provider {
        case .ollama:
            return Self.ollamaBanner(
                available: ollamaAvailable,
                membership: modelRegistry.localMembership(of: model),
                modelID: model.id
            )
        case .local:
            if LocalLLMSettings.configuredBaseURL() == nil {
                return BannerInfo(
                    icon: "network",
                    message: "Add a local model server URL in Settings to use this model.",
                    color: .orange
                )
            }
            if LocalLLMSettings.configuredModelID() == nil {
                return BannerInfo(
                    icon: "cpu",
                    message: "Choose a local model in Settings to use this model server.",
                    color: .orange
                )
            }
            return nil
        case .llamacpp:
            // Same words the chat path uses for the same probe result, through
            // the same owner. The launcher script and the auto-start variable
            // are not remedies for someone running the app (#6669); the remedy
            // is a button. Auto-start is off by default on every surface, so
            // starting the server is a deliberate act here (bc#6475).
            if llamacppStartInProgress {
                return BannerInfo(
                    icon: "hourglass",
                    message: L10n.LLMPanelExt.startingLocalServer,
                    color: .secondary
                )
            }
            if let problem = llamacppStartProblem {
                return BannerInfo(
                    icon: "exclamationmark.triangle.fill",
                    message: LocalRuntimeNotice.message(for: problem),
                    color: .orange,
                    action: startLocalServerAction(for: model.id)
                )
            }
            if let available = llamacppAvailable, !available {
                return BannerInfo(
                    icon: "exclamationmark.triangle.fill",
                    message: LocalRuntimeNotice.notRunning(.llamaServer),
                    color: .orange,
                    action: startLocalServerAction(for: model.id)
                )
            }
            if llamacppAvailable == true,
               !llamacppModels.contains(where: { $0 == model.id || $0.hasPrefix(model.id) }) {
                return BannerInfo(
                    icon: "arrow.down.circle",
                    message: LocalRuntimeNotice.message(
                        for: .modelNotServed(
                            kind: .llamaServer,
                            model: model.id,
                            available: llamacppModels
                        )
                    ),
                    color: .orange
                )
            }
            return nil
        case .mlx:
            return BannerInfo(
                icon: "applelogo",
                message: L10n.LLMPanelExt.mlxServerHint,
                color: .secondary
            )
        default:
            // Session readiness owns hosted supply and its Settings remedy.
            return nil
        }
    }

    /// Prepared answers, as in the offline sample, look like a model's. Say so,
    /// and offer the way back to one.
    private var preparedAnswersBanner: BannerInfo {
        BannerInfo(
            icon: "text.badge.checkmark",
            message: testbenchRunSettings.lastRuntimeError
                ?? String(localized: "This project uses prepared answers, not a model."),
            color: testbenchRunSettings.lastRuntimeError == nil ? .secondary : .orange,
            action: BannerAction(title: String(localized: "Use a real model")) {
                testbenchRunSettings.setMode(.live)
                let root = conversation.projectRoot
                Task {
                    await sessionReadiness.refresh(projectRoot: root.isEmpty ? nil : root, modelSource: .liveProvider)
                }
            }
        )
    }

    /// The Ollama banner from the probe's reachability and the registry's
    /// host-core verdict on the selected model. No banner until both are read.
    static func ollamaBanner(
        available: Bool?,
        membership: SelectedLocalModelStatus.Membership?,
        modelID: String
    ) -> BannerInfo? {
        if available == false {
            return BannerInfo(
                icon: "exclamationmark.triangle.fill",
                message: L10n.LLMPanelExt.ollamaNotRunning,
                color: .orange
            )
        }
        guard available == true,
              let membership,
              let message = LocalRuntimeNotice.ollamaInventory(membership, selected: modelID) else {
            return nil
        }
        var action: BannerAction?
        if case .noSupportedInstalled = membership {
            action = BannerAction(title: L10n.LLMPanelExt.openOfflineDemo) {
                SystemIntegrationActionDispatcher.dispatch(.startDemo)
            }
        }
        return BannerInfo(icon: "arrow.down.circle", message: message, color: .orange, action: action)
    }

    func checkOllamaStatus() {
        // Don't reset to nil — keeps the cached state visible while the async probe runs,
        // avoiding a transient "locked" flash on every menu open.
        guard let url = URL(string: "http://localhost:11434/api/tags") else { return }
        Task {
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                guard let httpResponse = response as? HTTPURLResponse,
                      httpResponse.statusCode == 200 else {
                    await MainActor.run {
                        ollamaAvailable = false
                        UserDefaults.standard.set(false, forKey: "burin_ollamaAvailable")
                        modelRegistry.reconcileLocalModelInventory(provider: .ollama, installed: nil)
                    }
                    return
                }
                let names = OllamaPreflight.installedModelNames(fromTags: data)
                await MainActor.run {
                    ollamaAvailable = true
                    UserDefaults.standard.set(true, forKey: "burin_ollamaAvailable")
                    modelRegistry.reconcileLocalModelInventory(provider: .ollama, installed: names)
                }
            } catch {
                await MainActor.run {
                    ollamaAvailable = false
                    UserDefaults.standard.set(false, forKey: "burin_ollamaAvailable")
                    modelRegistry.reconcileLocalModelInventory(provider: .ollama, installed: nil)
                }
            }
        }
    }

    /// The banner's "Start local server" remedy, or nil when there is no
    /// project to launch the script from. Runs the same launch-and-wait path
    /// the opt-in auto-start uses, then re-probes so the banner reflects the
    /// server's actual state rather than the button press.
    private func startLocalServerAction(for modelId: String) -> BannerAction? {
        let repoRoot = conversation.projectRoot
        guard !repoRoot.isEmpty else { return nil }
        return BannerAction(title: L10n.LLMPanelExt.startLocalServer) {
            guard ProjectPrograms.mayRun(in: repoRoot) else { return }
            llamacppStartInProgress = true
            llamacppStartProblem = nil
            let baseURL = ProcessInfo.processInfo.environment["LLAMACPP_BASE_URL"]
                ?? LlamaServerPreflight.defaultBaseURL
            Task {
                let problem = await LlamaServerPreflight.startServer(
                    model: modelId,
                    baseURL: baseURL,
                    repoRoot: repoRoot
                )
                await MainActor.run {
                    llamacppStartInProgress = false
                    llamacppStartProblem = problem
                    checkLlamacppStatus()
                }
            }
        }
    }

    func checkLlamacppStatus() {
        let base = ProcessInfo.processInfo.environment["LLAMACPP_BASE_URL"]
            ?? "http://localhost:8001"
        guard let url = URL(string: "\(base)/v1/models") else { return }
        Task {
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                guard let httpResponse = response as? HTTPURLResponse,
                      httpResponse.statusCode == 200 else {
                    await MainActor.run {
                        llamacppAvailable = false
                        UserDefaults.standard.set(false, forKey: "burin_llamacppAvailable")
                    }
                    return
                }
                let ids = LlamaServerPreflight.parseModelIds(from: data)
                await MainActor.run {
                    llamacppAvailable = true
                    llamacppModels = ids
                    UserDefaults.standard.set(true, forKey: "burin_llamacppAvailable")
                }
            } catch {
                await MainActor.run {
                    llamacppAvailable = false
                    UserDefaults.standard.set(false, forKey: "burin_llamacppAvailable")
                }
            }
        }
    }

    var inputPlaceholder: String {
        if conversation.pendingPlannerQuestion != nil {
            return "Answer the question above to continue."
        }
        // Only claim "open a folder" when no folder is actually open; a missing
        // API key has its own message (and the status banner names the provider).
        if !conversation.hasProjectOpen {
            return L10n.LLMPanelExt.placeholderNoFolder
        }
        if !conversation.isConfigured && !hasAnyKey {
            return L10n.LLMPanelExt.placeholderNoKey
        }
        switch conversation.chatMode {
        case .agent: return L10n.LLMPanelExt.placeholderAgent
        case .research: return L10n.LLMPanelExt.placeholderResearch
        case .plan: return L10n.LLMPanelExt.placeholderPlan
        case .architect: return L10n.LLMPanelExt.placeholderArchitect
        case .ask: return L10n.LLMPanelExt.placeholderAsk
        }
    }

    var canSend: Bool {
        guard conversation.canSubmitComposerMessage else { return false }
        if runtime.isProcessing {
            return conversation.canSteerActiveRun
                && !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if ComposerSendGate.readinessBlocksSend(
            hasEvaluated: sessionReadiness.hasEvaluated,
            report: sessionReadiness.report
        ) {
            return false
        }
        if !conversation.hasProjectOpen {
            // Sending starts a new project from the draft.
            return !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if dispatcherIsRouting || pendingDispatcherChoice != nil { return false }
        if conversation.pendingPlannerQuestion != nil { return false }
        if conversation.isConfigured && !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        // Allow "continue" when there's existing conversation history
        if conversation.isConfigured && !conversation.entries.isEmpty { return true }
        return false
    }

    /// Color for the context usage indicator based on actual window fill (not cumulative spend)
    var contextUsageColor: Color {
        let usage = resolvedContextUsagePercent
        if usage > 0.90 { return .red }
        if usage > 0.75 { return .orange }
        return .secondary
    }

    func formatTokenCount(_ count: Int) -> String {
        CostCalculator.formatTokenCount(count)
    }

    var selectedModelEffectiveContextWindow: Int {
        let model = modelRegistry.selectedModel
        if model.provider == .ollama {
            return OllamaRuntimeSettings.resolvedNumCtx()
        }
        return model.effectiveContextWindow
    }
}
