//
//  AgentModeView+Header.swift
//  burin
//

import SwiftUI
import BurinCore

// MARK: - AgentModeView Header, Welcome & Processing

extension AgentModeView {

    // MARK: - Header

    var agentHeader: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Text(L10n.AgentMode.productName)
                    .font(.burin(BurinFontSize.headline, weight: .bold))
                    .tracking(3)
                    .foregroundColor(BurinColors.accent)
                Text(L10n.AgentMode.title)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    .foregroundColor(.secondary)
            }

            Spacer()

            InferenceSpeedChip(speed: runtime.inferenceSpeed)

            TranscriptDensityPicker(store: TranscriptDensityStore.shared)

            modelPickerMenu

            if let usage = HarnSessionInspector.shared.metadataByPath[conversation.currentRunRecordPath ?? ""]?.usage,
               usage.totalTokens > 0 || (CostTracker.shared.showCostInChat && (usage.totalCost ?? 0) > 0) {
                let costText = CostTracker.shared.showCostInChat && (usage.totalCost ?? 0) > 0
                    ? ", \((usage.totalCost ?? 0) < 0.01 ? String(format: "$%.4f", usage.totalCost ?? 0) : String(format: "$%.2f", usage.totalCost ?? 0))"
                    : ""
                Text("\(formatTokenCount(usage.totalTokens))\(costText)")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.gray.opacity(0.6))
            } else if runtime.estimatedTokensUsed > 0 || (CostTracker.shared.showCostInChat && CostTracker.shared.sessionCostUSD > 0) {
                let costText = CostTracker.shared.showCostInChat && CostTracker.shared.sessionCostUSD > 0
                    ? ", \(CostTracker.shared.formattedConversationCost)"
                    : ""
                Text("\(formatTokenCount(runtime.estimatedTokensUsed))\(costText)")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.gray.opacity(0.6))
            }

            if !harnSidebarStore.workflowNotifications.isEmpty {
                WorkflowInboxBanner(
                    count: harnSidebarStore.workflowNotifications.count,
                    requiresAttention: harnSidebarStore.workflowNotifications.contains {
                        $0.kind.requiresAttention
                    },
                    action: openWorkflowInbox
                )
            }

            auditTrailButton

            if !conversation.entries.isEmpty {
                Button(action: { isConfirmingClearConversation = true }, label: {
                    Image(systemName: "trash")
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.gray)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(L10n.AgentMode.clearConversation)
                .accessibilityLabel(L10n.Accessibility.clearConversation)
                .accessibilityHint(L10n.AgentMode.clearConversationHint)
                .confirmationDialog(
                    L10n.AgentMode.clearConversation,
                    isPresented: $isConfirmingClearConversation,
                    titleVisibility: .visible
                ) {
                    Button(L10n.AgentMode.clearConversation, role: .destructive) {
                        conversation.clearConversation()
                        artifactManager.clearAll()
                    }
                    Button("Cancel", role: .cancel) { }
                } message: {
                    Text("This clears the whole transcript and any open artifacts. This can't be undone.")
                }
            }

            Button(action: {
                UserDefaults.standard.set(false, forKey: SettingsRegistry.agentModeEnabled.key)
                NotificationCenter.default.post(name: .toggleAgentMode, object: nil)
                        }, label: {
                HStack(spacing: 3) {
                    Image(systemName: "sidebar.squares.left")
                        .font(.burin(BurinFontSize.body))
                    Text(L10n.AgentMode.ideLayout)
                        .font(.burin(BurinFontSize.label))
                }
                .foregroundColor(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(BurinColors.sectionBackground)
                .continuousCornerRadius(BurinCornerRadius.sm)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .help(L10n.AgentMode.switchToIDELayoutHint)
            .accessibilityLabel(L10n.Accessibility.switchToIDELayout)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(BurinColors.surfaceSubtle)
    }

    /// Toggle button + popover for the per-session audit-trail panel.
    /// Anchored to the right of the header, beside
    /// the IDE-layout switcher. The badge surfaces the receipt count
    /// for the active project so users notice rationale before they
    /// open the panel.
    @ViewBuilder
    var auditTrailButton: some View {
        Button(action: { isAuditTrailPresented.toggle() }, label: {
            HStack(spacing: 4) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.burin(BurinFontSize.body))
                if let count = auditTrailController.store?.receipts.count, count > 0 {
                    Text("\(count)")
                        .font(.burin(BurinFontSize.label, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.accentColor)
                        .continuousCornerRadius(BurinCornerRadius.xxs)
                }
            }
            .foregroundColor(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
        })
        .buttonStyle(.plain)
        .plainButtonHover()
        .help("Tool-call audit trail")
        .accessibilityLabel("Audit trail")
        .accessibilityIdentifier("AgentMode.AuditTrailButton")
        .popover(isPresented: $isAuditTrailPresented, arrowEdge: .bottom) {
            if let store = auditTrailController.store {
                AuditTrailPanel(store: store)
                    .frame(minWidth: 420, idealWidth: 480, maxWidth: 560,
                           minHeight: 320, idealHeight: 420, maxHeight: 640)
            } else {
                Text("Open a project to view tool-call receipts.")
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .padding(24)
            }
        }
    }

    private var modelPickerMenu: some View {
        CatalogModelPickerButton(
            modelRegistry: modelRegistry,
            projectRoot: conversation.projectRoot,
            accessibilityIdentifier: "agent-model-picker",
            isProviderConfigured: ModelProviderStatus.isConfigured
        )
    }

    // MARK: - Welcome

    var agentWelcome: some View {
        VStack(spacing: 20) {
            VStack(spacing: 8) {
                Text(L10n.AgentMode.productName)
                    .font(.system(size: 36, weight: .bold))
                    .tracking(8)
                    .foregroundColor(BurinColors.accent)
                Text(L10n.AgentMode.agentMode)
                    .font(.burin(BurinFontSize.title, weight: .medium))
                    .foregroundColor(.secondary)
            }

            Text(L10n.AgentMode.welcomePrompt)
                .font(.burin(BurinFontSize.subheadline))
                .foregroundColor(.gray)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 500)

            if showPersonas {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L10n.Personas.title)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    PersonaManifestPickerRow(manifests: conversation.availablePersonas) { manifest in
                        conversation.invokePersona(manifest)
                    }
                    Button(action: { conversation.showPersonaManagerSheet = true }, label: {
                        Label(L10n.Personas.manage, systemImage: "person.crop.square.badge.gearshape")
                            .font(.burin(BurinFontSize.label, weight: .medium))
                    })
                    .buttonStyle(.plain)
                    .foregroundColor(BurinColors.accent)
                }
                .frame(maxWidth: 540)
            }

            VStack(alignment: .leading, spacing: 8) {
                agentSuggestion(L10n.AgentMode.suggestionExplainArchitecture)
                agentSuggestion(L10n.AgentMode.suggestionFixTypeScript)
                agentSuggestion(L10n.AgentMode.suggestionAddAuthTests)
                agentSuggestion(L10n.AgentMode.suggestionShowRoutingFiles)
            }
            .frame(maxWidth: 450)
        }
        .frame(maxWidth: .infinity)
    }

    func agentSuggestion(_ text: String) -> some View {
        Button(action: {
            inputText = text
            sendMessage()
                }, label: {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.accent.opacity(0.6))
                Text(text)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(BurinColors.accentWash)
            .continuousCornerRadius(BurinCornerRadius.md)
            .overlay(
                RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                    .stroke(BurinColors.accentMuted, lineWidth: 1)
            )
        })
        .buttonStyle(.plain)
        .plainButtonHover()
        .accessibilityLabel(text)
        .accessibilityHint(L10n.AgentMode.sendSuggestedPromptHint)
    }
}
