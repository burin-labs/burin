//
//  SettingsView+Costs.swift
//  burin
//
//  Settings sections: runtime environment, usage/cost tracking, and formatter config.
//

import SwiftUI
import AppKit
import BurinCore

extension SettingsView {

    // MARK: - Developer

    var developerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SettingsL10n.Costs.developer)
                .font(.system(.headline))
                .foregroundColor(BurinColors.accent)

            Text(SettingsL10n.Costs.developerHelp)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.gray)

            SettingsToggle(
                .debugMode,
                isOn: Binding(
                    get: { UserDefaults.standard.bool(forKey: "burin_debugMode") },
                    set: { UserDefaults.standard.set($0, forKey: "burin_debugMode") }
                )
            )

            SettingsToggle(.dispatcherMode, isOn: $dispatcherModeEnabled)

            SettingsToggle(
                .agentTestbench,
                isOn: Binding(
                    get: { UserDefaults.standard.bool(forKey: "burin_showAgentTestbench") },
                    set: { UserDefaults.standard.set($0, forKey: "burin_showAgentTestbench") }
                )
            )

            SettingsToggle(
                .showPersonas,
                isOn: Binding(
                    get: { UserDefaults.standard.bool(forKey: "burin_showPersonas") },
                    set: { UserDefaults.standard.set($0, forKey: "burin_showPersonas") }
                )
            )
        }
        .settingsSectionCard()
    }

    // MARK: - Runtime Environment

    var runtimeEnvironmentSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SettingsRow.runtimeEnvironment.title)
                .font(.system(.headline))
                .foregroundColor(BurinColors.accent)

            Text(SettingsRow.runtimeEnvironment.help)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.gray)

            // Default Shell
            runtimeRow(
                label: SettingsL10n.Costs.defaultShell,
                value: ProcessInfo.processInfo.environment["SHELL"] ?? "Unknown"
            )

            // Node.js
            runtimeRow(
                label: SettingsL10n.Costs.nodeJs,
                value: formatterService.cachedResolvedCommand("node") ?? SettingsL10n.Costs.notFound
            )

            // Project package manager
            runtimeRow(
                label: SettingsL10n.Costs.packageManager,
                value: detectedPackageManager()
            )

            Divider()

            Text(SettingsL10n.Costs.ollamaPerformance)
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                .foregroundColor(.gray)

            HStack {
                Text(SettingsL10n.Costs.contextWindow)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    .frame(width: 130, alignment: .trailing)

                Picker("", selection: Binding(
                    get: {
                        OllamaRuntimeSettings.resolvedNumCtx(
                            userDefaults: .standard,
                            environment: [:]
                        )
                    },
                    set: { UserDefaults.standard.set($0, forKey: OllamaRuntimeSettings.numCtxDefaultsKey) }
                )) {
                    Text("8K").tag(8192)
                    Text("16K").tag(16384)
                    Text("32K").tag(32768)
                    Text("64K").tag(65536)
                    Text("128K").tag(131072)
                    Text("256K").tag(262144)
                }
                .pickerStyle(.segmented)
                .frame(width: 280)
                Spacer()
            }
            .settingsSearchAnchor(SettingsRegistry.ollamaNumCtx)

            Text(SettingsL10n.Costs.contextWindowHelp)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.gray)

            HStack {
                Text(SettingsL10n.Costs.keepAlive)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    .frame(width: 130, alignment: .trailing)

                Picker("", selection: Binding(
                    get: {
                        OllamaRuntimeSettings.resolvedKeepAliveValue(
                            userDefaults: .standard,
                            environment: [:]
                        )
                    },
                    set: { UserDefaults.standard.set($0, forKey: OllamaRuntimeSettings.keepAliveDefaultsKey) }
                )) {
                    Text(SettingsL10n.Costs.fiveMin).tag("5m")
                    Text(SettingsL10n.Costs.thirtyMin).tag("30m")
                    Text(SettingsL10n.Costs.oneHour).tag("1h")
                    Text(SettingsL10n.Costs.forever).tag("-1")
                }
                .pickerStyle(.segmented)
                .frame(width: 240)
                Spacer()
            }
            .settingsSearchAnchor(SettingsRegistry.ollamaKeepAlive)

            Text(SettingsL10n.Costs.keepAliveHelp)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.gray)
        }
        .settingsSectionCard()
        .settingsSearchAnchor(SettingsRow.runtimeEnvironment)
    }

    private func runtimeRow(label: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                .frame(width: 130, alignment: .trailing)
            Text(value)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)
                .textSelection(.enabled)
            Spacer()
        }
    }

    private func detectedPackageManager() -> String {
        guard let root = WorkspaceSelection.shared.projectRoot else {
            return SettingsL10n.Costs.noProjectOpen
        }
        let fm = FileManager.default
        var detected: [String] = []
        if fm.fileExists(atPath: (root as NSString).appendingPathComponent("pnpm-lock.yaml")) {
            detected.append("pnpm")
        }
        if fm.fileExists(atPath: (root as NSString).appendingPathComponent("yarn.lock")) {
            detected.append("yarn")
        }
        if fm.fileExists(atPath: (root as NSString).appendingPathComponent("package-lock.json")) {
            detected.append("npm")
        }
        return detected.isEmpty ? SettingsL10n.Costs.noneDetected : detected.joined(separator: ", ")
    }

    // MARK: - Formatter Section

    // MARK: - On-device title status

    /// Status line under the auto-title toggle. Surfaces the on-device path and
    /// nudges the user toward Apple Intelligence when it is eligible-but-off.
    /// Stays silent (and falls back to cloud) when the device is ineligible or
    /// the framework is absent.
    @ViewBuilder
    var onDeviceTitleStatus: some View {
        switch onDeviceText.availability {
        case .available:
            onDeviceTitleBadge(
                systemImage: "lock.shield",
                color: .green,
                text: SettingsL10n.Costs.onDeviceTitlesActive
            )
        case .unavailable(.modelNotReady):
            onDeviceTitleBadge(
                systemImage: "arrow.down.circle",
                color: .secondary,
                text: SettingsL10n.Costs.onDeviceTitlesPreparing
            )
            .task {
                // Poll while model assets finish downloading/warming. The task is
                // cancelled automatically once availability changes and this
                // branch is replaced.
                while !Task.isCancelled, onDeviceText.availability == .unavailable(.modelNotReady) {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    onDeviceText.refreshAvailability()
                }
            }
        case .unavailable(.intelligenceNotEnabled):
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .foregroundColor(.orange)
                Text(SettingsL10n.Costs.onDeviceTitlesNudge)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                Button(SettingsL10n.Costs.onDeviceTitlesOpenSettings) {
                    openAppleIntelligenceSettings()
                }
                .buttonStyle(.link)
                .font(.burin(BurinFontSize.label))
            }
        case .unavailable(.deviceNotEligible), .unavailable(.frameworkUnavailable):
            EmptyView()
        }
    }

    private func onDeviceTitleBadge(systemImage: String, color: Color, text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .foregroundColor(color)
            Text(text)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
        }
    }

    private func openAppleIntelligenceSettings() {
        // Apple Intelligence & Siri settings pane on macOS 26.
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Siri-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Usage & Costs

    var usageCostsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SettingsL10n.Costs.usageAndCosts)
                .font(.system(.headline))
                .foregroundColor(BurinColors.accent)

            SettingsToggle(.showCostInChat, isOn: $costTracker.showCostInChat)

            SettingsToggle(.showUsageInComposer, isOn: $costTracker.showUsageInComposer)

            SettingsToggle(
                .autoGenerateTitles,
                isOn: Binding(
                    get: { autoGenerateTitles },
                    set: { enabled in
                        autoGenerateTitles = enabled
                        ConversationTitleSupport.setAutoGenerateTitles(enabled)
                    }
                )
            )

            if autoGenerateTitles {
                onDeviceTitleStatus
                    .onAppear { onDeviceText.refreshAvailability() }
            }

            SettingsToggle(.endOfTurnSummary, isOn: $sitrepEnabled)

            Divider()

            UsageSessionSummary(tracker: costTracker)

            // Per-model breakdown
            if !costTracker.perModelUsage.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text(SettingsL10n.Costs.perModelBreakdown)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))

                    // Header row
                    HStack(spacing: 0) {
                        Text(SettingsL10n.Costs.model)
                            .frame(width: 180, alignment: .leading)
                        Text(SettingsL10n.Costs.reqs)
                            .frame(width: 50, alignment: .trailing)
                        Text(SettingsL10n.Costs.inTokens)
                            .frame(width: 70, alignment: .trailing)
                        Text(SettingsL10n.Costs.outTokens)
                            .frame(width: 70, alignment: .trailing)
                        Text(SettingsL10n.Costs.cost)
                            .frame(width: 80, alignment: .trailing)
                    }
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .foregroundColor(.gray)

                    ForEach(costTracker.perModelUsage.sorted(by: { $0.value.totalCostUSD > $1.value.totalCostUSD }), id: \.key) { modelId, stats in
                        HStack(spacing: 0) {
                            Text(modelDisplayName(modelId))
                                .frame(width: 180, alignment: .leading)
                                .lineLimit(1)
                            Text("\(stats.requestCount)")
                                .frame(width: 50, alignment: .trailing)
                            Text(CostTracker.formatTokenCount(stats.inputTokens))
                                .frame(width: 70, alignment: .trailing)
                            Text(CostTracker.formatTokenCount(stats.outputTokens))
                                .frame(width: 70, alignment: .trailing)
                            Text(formatSettingsCost(stats.totalCostUSD))
                                .frame(width: 80, alignment: .trailing)
                        }
                        .font(.burin(BurinFontSize.label))
                    }
                }
            }

            Divider()

            // All-time cost
            VStack(alignment: .leading, spacing: 8) {
                Text(SettingsL10n.Costs.allTime)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))

                HStack(spacing: 16) {
                    UsageStatView(label: SettingsL10n.Costs.totalCost, value: costTracker.formattedAllTimeCost)
                    UsageStatView(label: SettingsL10n.Costs.totalRequests, value: "\(costTracker.allTimeRequestCount)")
                }
            }

            // Reset buttons
            HStack(spacing: 12) {
                Button(SettingsL10n.Costs.resetSession) { showResetSessionConfirm = true }
                    .font(.burin(BurinFontSize.body))
                    .alert(SettingsL10n.Costs.resetSessionConfirm, isPresented: $showResetSessionConfirm) {
                        Button(L10n.Common.cancel, role: .cancel) { }
                        Button(L10n.Common.reset, role: .destructive) { costTracker.resetSession() }
                    } message: {
                        Text(SettingsL10n.Costs.resetSessionHelp)
                    }

                Button(SettingsL10n.Costs.resetAllTime) { showResetAllTimeConfirm = true }
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.red)
                    .alert(SettingsL10n.Costs.resetAllTimeConfirm, isPresented: $showResetAllTimeConfirm) {
                        Button(L10n.Common.cancel, role: .cancel) { }
                        Button(SettingsL10n.Costs.resetEverything, role: .destructive) { costTracker.resetAllTime() }
                    } message: {
                        Text(SettingsL10n.Costs.resetAllTimeHelp)
                    }
            }
        }
    }

    private func modelDisplayName(_ modelId: String) -> String {
        // Shorten common model IDs for the table
        if modelId.hasPrefix("claude-") {
            return modelId
                .replacingOccurrences(of: "-20250514", with: "")
                .replacingOccurrences(of: "-20241022", with: "")
        }
        return modelId
    }

    private func formatSettingsCost(_ cost: Double) -> String {
        if cost < 0.01 {
            return String(format: "$%.4f", cost)
        } else {
            return String(format: "$%.2f", cost)
        }
    }

}

struct UsageSessionSummary: View {
    @ObservedObject var tracker: CostTracker

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(SettingsL10n.Costs.session)
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
            HStack(spacing: 16) {
                UsageStatView(label: SettingsL10n.Costs.cost, value: tracker.formattedCost)
                UsageStatView(label: SettingsL10n.Costs.requests, value: tracker.formattedSessionRequestCount)
            }
            HStack(spacing: 16) {
                UsageStatView(label: SettingsL10n.Costs.inputTokens, value: tracker.formattedSessionInputTokens)
                UsageStatView(label: SettingsL10n.Costs.outputTokens, value: tracker.formattedSessionOutputTokens)
            }
            HStack(spacing: 16) {
                UsageStatView(label: SettingsL10n.Costs.cacheRead, value: tracker.formattedSessionCacheReadTokens)
                UsageStatView(label: SettingsL10n.Costs.cacheWrite, value: tracker.formattedSessionCacheWriteTokens)
            }
        }
    }
}

private struct UsageStatView: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.gray)
            Text(value)
                .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
        }
        .frame(minWidth: 80, alignment: .leading)
    }
}
