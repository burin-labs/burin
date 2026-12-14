//
//  SessionReadinessBanner.swift
//  BurinApp
//
//  The launch/composer surface for a session readiness blocker. Turns already
//  refuse via `BurinSessionReadiness.blockingMessage`; this is what the user
//  sees before they invest a prompt.
//

import BurinCore
import SwiftUI

struct SessionReadinessBanner: View {
    let report: ReadinessReport
    @ObservedObject private var modelRegistry: ModelRegistry
    @ObservedObject private var privacyStore: PrivacyProfileStore

    init(
        report: ReadinessReport,
        modelRegistry: ModelRegistry = .shared,
        privacyStore: PrivacyProfileStore = .shared
    ) {
        self.report = report
        self.modelRegistry = modelRegistry
        self.privacyStore = privacyStore
    }

    var body: some View {
        if let blocker = report.blockers.first?.outcome.blocker {
            let model = suggestedModel(for: blocker.action)
            let hasPrimaryAction = blocker.action == .openSample || model != nil
            VStack(alignment: .leading, spacing: 4) {
                // Title and actions share a row when both fit whole; otherwise
                // the actions wrap below. The title is never truncated.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        title(for: blocker, hasPrimaryAction: hasPrimaryAction)
                            .fixedSize()
                        Spacer(minLength: 0)
                        actions(for: blocker, model: model, hasPrimaryAction: hasPrimaryAction)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        title(for: blocker, hasPrimaryAction: hasPrimaryAction)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            actions(for: blocker, model: model, hasPrimaryAction: hasPrimaryAction)
                        }
                    }
                }
                if let disclosure = suggestedModelDisclosure(for: blocker.action), model != nil {
                    // Where this conversation's prompts go, never truncated; the
                    // full provider list lives in privacy settings.
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(disclosure)
                            .fixedSize(horizontal: false, vertical: true)
                        Button {
                            NotificationCenter.default.post(name: .openSettings, object: SettingsDestination.privacy)
                        } label: {
                            Text(L10n.Settings.title).underline()
                        }
                        .buttonStyle(.plain)
                    }
                    .font(AgentTypography.font(11, minimum: 10))
                    if let error = privacyStore.persistenceError {
                        Text(error).font(AgentTypography.font(11, minimum: 10))
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Color.orange.opacity(0.08))
            .accessibilityIdentifier("session-readiness-banner")
        }
    }

    private func title(for blocker: ReadinessBlocker, hasPrimaryAction: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.burin(BurinFontSize.body, weight: .medium))
                .foregroundColor(.orange)
            Text(hasPrimaryAction ? blocker.summary : blocker.message)
                .font(AgentTypography.font(11, minimum: 10))
                .foregroundColor(.orange)
                .help(blocker.message)
        }
    }

    @ViewBuilder
    private func actions(for blocker: ReadinessBlocker, model: LLMModel?, hasPrimaryAction: Bool) -> some View {
        if blocker.cause == .modelSupplyUnavailable {
            if let model {
                // The disclosure line names the provider, so the button names the model.
                BurinActionButton(
                    title: L10n.LLMPanelExt.useInstalledModel(model.displayName ?? model.name),
                    isCompact: true
                ) {
                    guard acceptProviders(for: blocker.action) else { return }
                    modelRegistry.selectModel(model)
                }
            }
            if blocker.action == .openSample {
                BurinActionButton(title: L10n.LLMPanelExt.openOfflineDemo, isCompact: true) {
                    SystemIntegrationActionDispatcher.dispatch(.startDemo)
                }
            }
            // A saved choice that cannot run is never replaced silently;
            // an installed local model is offered as one explicit click.
            if !hasPrimaryAction,
               let local = modelRegistry.installedLocalModel,
               local != modelRegistry.selectedModel {
                BurinActionButton(
                    title: L10n.LLMPanelExt.useInstalledModel(local.displayName ?? local.name),
                    isCompact: true
                ) {
                    modelRegistry.selectModel(local)
                }
                .accessibilityHint("Switch the assistant to a model installed on this Mac")
            }
            if !hasPrimaryAction {
                BurinActionButton(title: L10n.Settings.modelsAndKeys, isCompact: true) {
                    NotificationCenter.default.post(name: .openSettings, object: SettingsDestination.apiKeys)
                }
                .accessibilityHint("Open model and API key settings")
            }
        }
    }

    private func suggestedModel(for action: ReadinessAction?) -> LLMModel? {
        guard case let .selectModel(provider, modelID, _)? = action,
              let providerType = LLMProviderType.fromRegistryName(provider) else { return nil }
        return modelRegistry.model(id: modelID, provider: providerType)
    }

    private func configuredProviders(for action: ReadinessAction?) -> [String]? {
        switch action {
        case let .selectModel(_, _, providers)?: return providers
        default: return nil
        }
    }

    private func acceptProviders(for action: ReadinessAction?) -> Bool {
        guard let providers = configuredProviders(for: action) else { return false }
        guard HarnLLMEnvironment.configuredHostedProviderIDs(
            projectRoot: BurinSessionReadiness.shared.projectRoot
        ) == providers else {
            Task { await BurinSessionReadiness.shared.refresh() }
            return false
        }
        return privacyStore.acceptHostedProviders(providers)
    }

    private func suggestedModelDisclosure(for action: ReadinessAction?) -> String? {
        guard case let .selectModel(provider, _, configured)? = action else { return nil }
        return HostedProviderL10n.suggestedModelDisclosure(
            provider: ProviderRegistry.shared.provider(named: provider)?.displayName ?? provider,
            hasOtherProviders: configured.contains { $0 != provider }
        )
    }
}
