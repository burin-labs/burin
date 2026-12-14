//
//  SettingsView+Agent.swift
//  burin
//
//  Settings sections: agent configuration and command safety.
//

import SwiftUI
import BurinCore

extension SettingsView {

    // MARK: - Agent Settings

    var agentSettingsSection: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.md) {
            defaultWorkspaceMountModePicker

            Divider()

            RewindSettingsRow()

            Divider()

            SettingsToggle(
                .showWelcomeTips,
                isOn: Binding(
                    get: { UserDefaults.standard.bool(forKey: "burin_showWelcomeTips") != false },
                    set: { UserDefaults.standard.set($0, forKey: "burin_showWelcomeTips") }
                )
            )

            Divider()

            SettingsToggle(
                SettingsRegistry.ambientAdvisor,
                title: SettingsL10n.Agent.ambientAdvisor,
                subtitle: SettingsL10n.Agent.ambientAdvisorHelp,
                isOn: $ambientAdvisorEnabled
            )
            .onChange(of: ambientAdvisorEnabled) { _, newValue in
                let wasEnabled = AmbientAdvisorSettings.isEnabled()
                AmbientAdvisorSettings.setEnabled(newValue)
                if wasEnabled && !newValue {
                    ambientAdvisorTelemetry.recordManualDisable()
                }
            }

            if ambientAdvisorEnabled {
                ambientAdvisorTelemetryRow
            }

            Divider()

            SettingsToggle(
                .reuseLastDebugPrompt,
                isOn: Binding(
                    get: { UserDefaults.standard.bool(forKey: "burin_debugReuseLastPrompt") },
                    set: { UserDefaults.standard.set($0, forKey: "burin_debugReuseLastPrompt") }
                )
            )

            Divider()

            SettingsToggle(
                .allowBreakpointsInAnyFile,
                isOn: Binding(
                    get: { UserDefaults.standard.bool(forKey: BreakpointSupportPolicy.allowAnyFileDefaultsKey) },
                    set: { UserDefaults.standard.set($0, forKey: BreakpointSupportPolicy.allowAnyFileDefaultsKey) }
                )
            )

            Divider()

            SettingsToggle(
                SettingsRegistry.agentModeEnabled,
                title: SettingsL10n.Agent.agentFirstMode,
                subtitle: SettingsL10n.Agent.agentFirstModeHelp,
                isOn: $agentModeEnabled
            )
            .onChange(of: agentModeEnabled) { _, newValue in
                UserDefaults.standard.set(newValue, forKey: SettingsRegistry.agentModeEnabled.key)
                NotificationCenter.default.post(name: .toggleAgentMode, object: nil)
            }

            Divider()

            SettingsLabeledSegmentedPicker(
                title: SettingsRow.approvalMode.title,
                selection: $approvalMode
            ) {
                ForEach(ApprovalMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            } footer: {
                Text(approvalMode.description)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.accent.opacity(0.7))
            }
            .onChange(of: approvalMode) { _, newValue in
                UserDefaults.standard.set(newValue.rawValue, forKey: "burin_approvalMode")
                switch newValue {
                case .suggest:
                    autoToolUse = false
                case .autoEdit, .autoReview:
                    autoToolUse = true
                case .fullAuto:
                    autoToolUse = true
                }
                UserDefaults.standard.set(autoToolUse, forKey: "burin_autoToolUse")
            }
            .settingsSearchAnchor(SettingsRow.approvalMode)

            Divider()

            // Prompt-injection defense posture
            SecurityModePicker()
                .settingsSearchAnchor(SettingsRow.promptInjectionDefense)

            GuardModelSettingsPanel(store: guardModelSettings, projectRoot: conversation.projectRoot)
                .settingsSearchAnchor(SettingsRow.protectionModels)

            Divider()

            SettingsLabeledSegmentedPicker(
                title: SettingsRow.diffReviewStyle.title,
                help: SettingsRow.diffReviewStyle.help,
                selection: $diffReviewStyle
            ) {
                ForEach(DiffReviewStyle.allCases, id: \.self) { style in
                    Text(style.label).tag(style.rawValue)
                }
            }
            .onChange(of: diffReviewStyle) { _, newValue in
                PendingEditsManager.shared.diffReviewStyle = DiffReviewStyle.persisted(newValue)
            }
            .settingsSearchAnchor(SettingsRow.diffReviewStyle)

            Divider()

            SettingsLabeledSegmentedPicker(
                title: SettingsRow.sendShortcut.title,
                selection: $inputSubmitMode
            ) {
                ForEach(InputSubmitMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            } footer: {
                Text(inputSubmitMode.description)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.accent.opacity(0.7))
            }
            .onChange(of: inputSubmitMode) { _, newValue in
                UserDefaults.standard.set(newValue.rawValue, forKey: "burin_inputSubmitMode")
            }
            .settingsSearchAnchor(SettingsRow.sendShortcut)

            // Web tools (search + fetch)
            Divider()

            SettingsToggle(
                SettingsRegistry.enableWebTools,
                title: SettingsL10n.Agent.enableWebTools,
                subtitle: SettingsL10n.Agent.enableWebToolsHelp,
                isOn: Binding(
                    get: { SettingsRegistry.bool(for: SettingsRegistry.enableWebTools) },
                    set: { UserDefaults.standard.set($0, forKey: SettingsRegistry.enableWebTools.key) }
                )
            )

            Divider()

            siblingProjectDetectionRows

            Divider()

            conversationLanguagePicker

            Divider()

            SettingsToggle(.inlineSuggestions, isOn: $enableGhostText)
            .onChange(of: enableGhostText) { _, newValue in
                UserDefaults.standard.set(newValue, forKey: "enableGhostText")
            }

            // Ghost text provider picker (only shown when ghost text is enabled)
            if enableGhostText {
                HStack {
                    Text(SettingsL10n.Agent.ghostTextProvider)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                        .frame(width: 150, alignment: .leading)

                    Picker("", selection: $ghostTextProvider) {
                        ForEach(LLMProviderType.allCases, id: \.rawValue) { provider in
                            Text(provider.rawValue).tag(provider)
                        }
                    }
                    .pickerStyle(.menu)
                    .onChange(of: ghostTextProvider) { _, newValue in
                        UserDefaults.standard.set(newValue.rawValue, forKey: CompletionModelSettings.providerDefaultsKey)
                    }

                    Spacer()
                }

                HStack {
                    Text(SettingsL10n.Agent.ghostTextModel)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                        .frame(width: 150, alignment: .leading)

                    TextField(CompletionModelSettings.defaultModel, text: $ghostTextModel)
                        .textFieldStyle(.burin)
                        .onSubmit {
                            UserDefaults.standard.set(
                                ghostTextModel.trimmingCharacters(in: .whitespacesAndNewlines),
                                forKey: CompletionModelSettings.modelDefaultsKey
                            )
                        }
                        .onChange(of: ghostTextModel) { _, newValue in
                            UserDefaults.standard.set(
                                newValue.trimmingCharacters(in: .whitespacesAndNewlines),
                                forKey: CompletionModelSettings.modelDefaultsKey
                            )
                        }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(SettingsL10n.Agent.ghostTextDisabledLanguages)
                            .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                            .frame(width: 150, alignment: .leading)

                        TextField("markdown, json", text: $ghostTextDisabledLanguages)
                            .textFieldStyle(.burin)
                            .onSubmit {
                                CompletionModelSettings.saveDisabledLanguagesText(ghostTextDisabledLanguages)
                            }
                            .onChange(of: ghostTextDisabledLanguages) { _, newValue in
                                CompletionModelSettings.saveDisabledLanguagesText(newValue)
                            }
                    }

                    Text(SettingsL10n.Agent.ghostTextDisabledLanguagesHelp)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.gray)
                        .padding(.leading, 150)
                }

                inlineCompletionPolicyRows
                inlineCompletionPrivacyBadge
                ghostTextTelemetryRow
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(SettingsRow.defaultShell.title)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                        .frame(width: 120, alignment: .leading)

                    Picker("Shell", selection: Binding(
                        get: { ShellPathResolver.preferredShell() },
                        set: { UserDefaults.standard.set($0, forKey: ShellPathResolver.userDefaultsKey) }
                    )) {
                        ForEach(shellCatalog.shells, id: \.path) { shell in
                            Text("\(shell.label) (\(shell.path))")
                                .tag(shell.path)
                        }
                    }
                    .pickerStyle(.menu)

                    Spacer()
                }

                if let unavailable = shellCatalog.unavailableConfiguredShell {
                    Text("Configured shell unavailable: \(unavailable.path). Burin will use \(ShellPathResolver.preferredShell()).")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.orange)
                        .padding(.leading, 120)
                }
            }
            .settingsSearchAnchor(SettingsRow.defaultShell)

            Divider()

            // Max agent iterations
            HStack {
                Text(SettingsRow.maxAgentSteps.title)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    .frame(width: 120, alignment: .leading)

                Picker("", selection: Binding(
                    get: {
                        let val = UserDefaults.standard.integer(forKey: "burin_maxIterations")
                        // Default to 25 if not set (integer returns 0 for missing keys)
                        return val == 0 ? 25 : val
                    },
                    set: { UserDefaults.standard.set($0, forKey: "burin_maxIterations") }
                )) {
                    Text("10").tag(10)
                    Text("15").tag(15)
                    Text("25").tag(25)
                    Text("50").tag(50)
                }
                .pickerStyle(.segmented)
                .frame(width: 200)

                Spacer()
            }
            .settingsSearchAnchor(SettingsRow.maxAgentSteps)

            Text(SettingsRow.maxAgentSteps.help)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.gray)

            Divider()

            // New project & environment toggles
            Text(SettingsRow.aiProjectCreation.section)
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                .foregroundColor(.gray)

            SettingsToggle(
                .aiProjectCreation,
                isOn: Binding(
                    get: { UserDefaults.standard.object(forKey: "burin_aiProjectCreation") as? Bool ?? true },
                    set: { UserDefaults.standard.set($0, forKey: "burin_aiProjectCreation") }
                )
            )

            SettingsToggle(
                .autoUpdateSkills,
                isOn: Binding(
                    get: { UserDefaults.standard.object(forKey: "burin_autoUpdateSkills") as? Bool ?? true },
                    set: { UserDefaults.standard.set($0, forKey: "burin_autoUpdateSkills") }
                )
            )

            SettingsToggle(
                .proactiveEnvironmentSuggestions,
                isOn: Binding(
                    get: { UserDefaults.standard.object(forKey: "burin_envProactiveFixes") as? Bool ?? true },
                    set: { UserDefaults.standard.set($0, forKey: "burin_envProactiveFixes") }
                )
            )

            SettingsToggle(.showEstimatedTokenCost, isOn: $costTracker.showCostEstimates)

            SettingsToggle(.showExactUSD, isOn: $costTracker.showExactUSD)
        }
        .settingsSectionCard()
    }

    // MARK: - Command Preapprovals

    var commandAllowlistSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SettingsRow.commandPreapprovals.title)
                .font(.system(.headline))
                .foregroundColor(BurinColors.accent)

            Text(SettingsRow.commandPreapprovals.help)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.gray)

            // Allowlist editor
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(SettingsL10n.Agent.allowedCommandExecutables)
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                        .foregroundColor(BurinColors.accent.opacity(0.7))
                    Spacer()
                    Button(L10n.Settings.resetToDefaults) {
                        commandAllowlist.resetToDefaults()
                        commandAllowlistText = commandAllowlist.allowedCommands.joined(separator: "\n")
                    }
                    .font(.burin(BurinFontSize.label))
                    .buttonStyle(.borderless)
                    .foregroundColor(BurinColors.accent)
                }

                TextEditor(text: $commandAllowlistText)
                    .font(.burin(BurinFontSize.body))
                    .frame(height: 120)
                    .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
                    .overlay(
                        RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                            .stroke(BurinColors.accentOverlay, lineWidth: 1)
                    )
                    .continuousCornerRadius(BurinCornerRadius.md)
                    .onChange(of: commandAllowlistText) { _, newValue in
                        let commands = newValue
                            .components(separatedBy: "\n")
                            .map { $0.trimmingCharacters(in: .whitespaces) }
                            .filter { !$0.isEmpty }
                        commandAllowlist.allowedCommands = commands
                    }
            }
        }
        .settingsSectionCard()
        .settingsSearchAnchor(SettingsRow.commandPreapprovals)
    }

    private var siblingProjectDetectionRows: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsToggle(
                .siblingProjectDetection,
                isOn: Binding(
                    get: { siblingProjectDetectionEnabled },
                    set: { enabled in
                        siblingProjectDetectionEnabled = enabled
                        SiblingProjectDetectionSettings.setEnabled(enabled)
                    }
                )
            )

            HStack {
                Text("Minimum name length")
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    .frame(width: 150, alignment: .leading)
                Stepper(
                    "\(siblingProjectDetectionThreshold) characters",
                    value: Binding(
                        get: { siblingProjectDetectionThreshold },
                        set: { value in
                            let clamped = SiblingProjectDetectionSettings.clampedThreshold(value)
                            siblingProjectDetectionThreshold = clamped
                            SiblingProjectDetectionSettings.setMinimumNameLength(clamped)
                        }
                    ),
                    in: SiblingProjectDetectionSettings.thresholdRange
                )
                .disabled(!siblingProjectDetectionEnabled)
            }
        }
    }

    private var defaultWorkspaceMountModePicker: some View {
        SettingsLabeledSegmentedPicker(
            title: SettingsL10n.Agent.defaultMountMode,
            help: SettingsL10n.Agent.defaultMountModeHelp,
            selection: $defaultWorkspaceMountMode
        ) {
            ForEach(MountMode.allCases) { mode in
                Text(mode.displayName).tag(mode)
            }
        } footer: {
            Text(defaultWorkspaceMountMode.permissionSummary)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(BurinColors.accent.opacity(0.7))
        }
        .onChange(of: defaultWorkspaceMountMode) { _, newValue in
            DefaultWorkspaceMountModeSettings.set(newValue)
        }
        .settingsSearchAnchor(SettingsRegistry.defaultWorkspaceMountMode)
    }

    private var inlineCompletionPolicyRows: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(SettingsL10n.Agent.inlineCompletionLatencyBudget)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    .frame(width: 150, alignment: .leading)
                Slider(
                    value: Binding(
                        get: { Double(InlineCompletionPolicy.latencyBudgetMs()) },
                        set: { InlineCompletionPolicy.setLatencyBudgetMs(Int($0)) }
                    ),
                    in: Double(InlineCompletionPolicy.minLatencyBudgetMs)...Double(InlineCompletionPolicy.maxLatencyBudgetMs),
                    step: 10
                )
                Text("\(InlineCompletionPolicy.latencyBudgetMs()) ms")
                    .font(.burin(BurinFontSize.label))
                    .monospacedDigit()
                    .frame(width: 60, alignment: .trailing)
            }

            HStack {
                Text(SettingsL10n.Agent.inlineCompletionCostCap)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    .frame(width: 150, alignment: .leading)
                TextField(
                    "0 (no cap)",
                    value: Binding(
                        get: { InlineCompletionPolicy.costCapPer1kUSD() },
                        set: { InlineCompletionPolicy.setCostCapPer1kUSD($0) }
                    ),
                    format: .number.precision(.fractionLength(0...4))
                )
                .textFieldStyle(.burin)
                .frame(maxWidth: 120)
                Text("USD / 1,000 suggestions")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                Spacer()
            }

            HStack {
                Text(SettingsL10n.Agent.inlineCompletionReplayMode)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    .frame(width: 150, alignment: .leading)
                Picker(
                    "",
                    selection: Binding(
                        get: { InlineCompletionPolicy.replayMode() },
                        set: { InlineCompletionPolicy.setReplayMode($0) }
                    )
                ) {
                    Text(SettingsL10n.Agent.inlineCompletionReplayFull).tag(InlineCompletionReplayMode.full)
                    Text(SettingsL10n.Agent.inlineCompletionReplayMetadata).tag(InlineCompletionReplayMode.metadataOnly)
                    Text(SettingsL10n.Agent.inlineCompletionReplayOff).tag(InlineCompletionReplayMode.off)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 360)
                Spacer()
            }

            SettingsToggle(
                .inlineSuggestionHistory,
                isOn: Binding(
                    get: { InlineCompletionPolicy.trustEmitEnabled() },
                    set: { InlineCompletionPolicy.setTrustEmitEnabled($0) }
                )
            )

            Text(SettingsL10n.Agent.inlineCompletionPolicyHelp)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
                .padding(.leading, 150)
        }
    }

    @ViewBuilder
    private var inlineCompletionPrivacyBadge: some View {
        let route = CompletionModelSettings.route()
        let isLocal = InlineCompletionPolicy.isLocalProvider(route.provider)
        HStack(spacing: 8) {
            Image(systemName: isLocal ? "lock.shield" : "globe")
                .foregroundColor(isLocal ? .green : .orange)
            Text(isLocal
                ? SettingsL10n.Agent.inlineCompletionPrivacyLocal
                : String(format: SettingsL10n.Agent.inlineCompletionPrivacyRemoteFormat, route.provider.rawValue))
                .font(.burin(BurinFontSize.label))
                .foregroundColor(isLocal ? .secondary : .orange)
        }
        .padding(.leading, 150)
    }

    private var ghostTextTelemetryRow: some View {
        let stats = ghostTextTelemetry.snapshot
        return VStack(alignment: .leading, spacing: 6) {
            Text(SettingsL10n.Agent.ghostTextTelemetry)
                .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
            HStack(spacing: 14) {
                telemetryPill(String(localized: "Suggested"), "\(stats.shownCount)")
                telemetryPill(String(localized: "Accepted"), "\(stats.acceptedCount)")
                telemetryPill(String(localized: "Accepted %"), percent(stats.acceptanceRate))
                telemetryPill(String(localized: "Avg time"), "\(Int(stats.averageLatencyMs.rounded())) ms")
                telemetryPill(String(localized: "Cache hits"), "\(stats.cacheHitCount)")
                telemetryPill(String(localized: "Timeouts"), "\(stats.timeoutCount)")
                telemetryPill(String(localized: "Cost / 1,000"), stats.costPerThousandCompletionsUSD.map(CostCalculator.formatCost) ?? SettingsL10n.Agent.completionCostUnavailable)
                telemetryPill(String(localized: "Edit jumps"), "\(stats.nextEditShownCount)")
                telemetryPill(String(localized: "Jumps accepted"), "\(stats.nextEditAcceptedCount)")
            }

            Button("Reset activity") {
                ghostTextTelemetry.reset()
            }
            .font(.burin(BurinFontSize.label))
            .buttonStyle(.borderless)
        }
    }

    private var ambientAdvisorTelemetryRow: some View {
        let stats = ambientAdvisorTelemetry.snapshot
        return VStack(alignment: .leading, spacing: 6) {
            Text(SettingsL10n.Agent.ambientAdvisorActivity)
                .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
            HStack(spacing: 14) {
                telemetryPill(String(localized: "Shown"), "\(stats.shownCount)")
                telemetryPill(String(localized: "Accepted"), percent(stats.acceptRate))
                telemetryPill(String(localized: "Dismissed"), percent(stats.dismissRate))
                telemetryPill(String(localized: "Disabled"), percent(stats.manualDisableRate))
            }

            Button(SettingsL10n.Agent.resetSuggestionActivity) {
                ambientAdvisorTelemetry.reset()
            }
            .font(.burin(BurinFontSize.label))
            .buttonStyle(.borderless)
        }
    }

    private func telemetryPill(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.secondary)
            Text(value)
                .font(.burin(BurinFontSize.label, weight: .semibold))
                .monospacedDigit()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(BurinColors.surfaceChrome)
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func percent(_ value: Double) -> String {
        String(format: "%.0f%%", value * 100)
    }

    private var shellCatalog: ShellPathResolver.ShellCatalog {
        ShellPathResolver.shellCatalog()
    }

    // MARK: - Conversation language picker

    var conversationLanguagePicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(SettingsRow.conversationLanguage.title)
                .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
            Text(SettingsRow.conversationLanguage.help)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.gray)

            Picker("", selection: $conversationLanguage) {
                ForEach(ConversationLanguage.allCases, id: \.self) { lang in
                    Text(conversationLanguageRowLabel(lang)).tag(lang)
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: 320, alignment: .leading)
            .onChange(of: conversationLanguage) { _, newValue in
                let needsRestart = ConversationLanguagePreference.save(newValue)
                conversationLanguageRestartHintVisible = needsRestart && newValue != .system
            }

            if conversationLanguageRestartHintVisible {
                Text(SettingsL10n.Agent.restartRequiredForUI)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.accent.opacity(0.85))
            }
        }
        .settingsSearchAnchor(SettingsRow.conversationLanguage)
    }

    private func conversationLanguageRowLabel(_ lang: ConversationLanguage) -> String {
        switch lang {
        case .system:
            return String(localized: "System default")
        default:
            // Show "Français — French" so a French-only reader recognizes their
            // language and an English reader still sees the English label.
            return "\(lang.nativeName) — \(lang.displayName)"
        }
    }
}
