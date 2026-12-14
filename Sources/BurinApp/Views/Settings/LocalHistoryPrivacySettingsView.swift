//
//  LocalHistoryPrivacySettingsView.swift
//  BurinApp
//

import BurinCore
import SwiftUI

struct LocalHistoryPrivacySettingsView: View {
    @ObservedObject var conversation: ConversationManager

    @State private var retentionDays = 30
    @State private var statusText = SettingsL10n.Privacy.readingPolicy
    @State private var errorText: String?
    @State private var isWorking = false
    @State private var activeOperationID: UUID?
    @State private var showClearConfirmation = false

    private var projectRoot: String { conversation.projectRoot }
    private var retentionWindowIsValid: Bool {
        retentionDays == 0 || (1...3650).contains(retentionDays)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SettingsL10n.Privacy.sectionTitle)
                .font(.system(.headline))
                .foregroundColor(BurinColors.accent)

            Text(SettingsL10n.Privacy.sectionHelp)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.gray)

            if projectRoot.isEmpty {
                Text(SettingsL10n.Privacy.openProjectHelp)
                    .foregroundStyle(.secondary)
            } else {
                HStack(alignment: .center, spacing: 8) {
                    Text(SettingsL10n.Privacy.keepHistory)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                        .frame(width: 130, alignment: .trailing)

                    TextField(SettingsL10n.Privacy.days, value: $retentionDays, format: .number)
                        .textFieldStyle(.burin)
                        .frame(width: 90)
                        .disabled(retentionDays == 0)

                    Toggle(SettingsL10n.Privacy.forever, isOn: Binding(
                        get: { retentionDays == 0 },
                        set: { keepForever in
                            retentionDays = keepForever ? 0 : 30
                        }
                    ))
                    .toggleStyle(.burinCheckbox)

                    Text(retentionDays == 0 ? "" : SettingsL10n.Privacy.dayUnit)
                        .foregroundStyle(.secondary)

                    Button(SettingsL10n.Privacy.apply) {
                        Task { await applyRetentionWindow() }
                    }
                    .disabled(isWorking || !retentionWindowIsValid)
                }
                .settingsSearchAnchor(SettingsRegistry.historyRetentionDays)

                Text(statusText)
                    .font(.burin(BurinFontSize.label))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("local-history-retention-status")

                if let errorText {
                    Text(errorText)
                        .font(.burin(BurinFontSize.label))
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("local-history-retention-error")
                }

                Divider()

                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(SettingsL10n.Privacy.forgetTitle)
                            .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                        Text(SettingsL10n.Privacy.forgetHelp)
                            .font(.burin(BurinFontSize.label))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(SettingsL10n.Privacy.forgetButton, role: .destructive) {
                        showClearConfirmation = true
                    }
                    .disabled(isWorking || conversation.isProcessing)
                    .accessibilityIdentifier("forget-local-project-history")
                }
                if conversation.isProcessing {
                    Text(SettingsL10n.Privacy.activeRunHelp)
                        .font(.burin(BurinFontSize.label))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .settingsSectionCard()
        .task(id: projectRoot) {
            await loadStatus()
        }
        .alert(SettingsL10n.Privacy.forgetConfirmationTitle, isPresented: $showClearConfirmation) {
            Button(SettingsL10n.Privacy.cancel, role: .cancel) {}
            Button(SettingsL10n.Privacy.forgetConfirmationButton, role: .destructive) {
                Task { await clearHistory() }
            }
        } message: {
            Text(SettingsL10n.Privacy.forgetConfirmationHelp)
        }
    }

    @MainActor
    private func loadStatus() async {
        let requestedProjectRoot = projectRoot
        guard !requestedProjectRoot.isEmpty else { return }
        let operationID = beginOperation()
        defer { finishOperation(operationID) }
        do {
            let status = try await NativeHistoryRetention.status(projectRoot: requestedProjectRoot)
            guard projectRoot == requestedProjectRoot,
                  activeOperationID == operationID else { return }
            retentionDays = status.retentionDays
            statusText = status.summary
            errorText = status.lastReceipt?.errors.isEmpty == false
                ? status.lastReceipt?.errors.joined(separator: "\n")
                : nil
        } catch {
            guard projectRoot == requestedProjectRoot,
                  activeOperationID == operationID else { return }
            errorText = error.localizedDescription
        }
    }

    @MainActor
    private func applyRetentionWindow() async {
        let requestedProjectRoot = projectRoot
        guard !requestedProjectRoot.isEmpty else { return }
        let operationID = beginOperation()
        defer { finishOperation(operationID) }
        do {
            let status = try await NativeHistoryRetention.setRetentionDays(
                retentionDays,
                projectRoot: requestedProjectRoot
            )
            guard projectRoot == requestedProjectRoot,
                  activeOperationID == operationID else { return }
            statusText = status.summary
            errorText = nil
        } catch {
            guard projectRoot == requestedProjectRoot,
                  activeOperationID == operationID else { return }
            errorText = error.localizedDescription
        }
    }

    @MainActor
    private func clearHistory() async {
        let requestedProjectRoot = projectRoot
        guard !requestedProjectRoot.isEmpty else { return }
        guard !conversation.isProcessing else {
            errorText = SettingsL10n.Privacy.activeRunHelp
            return
        }
        let operationID = beginOperation()
        defer { finishOperation(operationID) }
        do {
            let receipt = try await ChatHistoryService.shared.forgetProjectHistory(
                projectRoot: requestedProjectRoot
            )
            guard projectRoot == requestedProjectRoot,
                  activeOperationID == operationID else { return }
            conversation.clearConversation()
            statusText = receipt.summary
            errorText = nil
        } catch {
            guard projectRoot == requestedProjectRoot,
                  activeOperationID == operationID else { return }
            errorText = error.localizedDescription
        }
    }

    @MainActor
    private func beginOperation() -> UUID {
        let id = UUID()
        activeOperationID = id
        isWorking = true
        return id
    }

    @MainActor
    private func finishOperation(_ id: UUID) {
        guard activeOperationID == id else { return }
        activeOperationID = nil
        isWorking = false
    }
}
