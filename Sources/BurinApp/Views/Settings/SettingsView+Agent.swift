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

    /// Language and tips: about the app, not the agent, so they sit in General.
    var appSection: some View {
        Section {
            conversationLanguagePicker

            SettingsToggle(
                .showWelcomeTips,
                isOn: Binding(
                    get: { UserDefaults.standard.bool(forKey: "burin_showWelcomeTips") != false },
                    set: { UserDefaults.standard.set($0, forKey: "burin_showWelcomeTips") }
                )
            )
        } header: {
            SettingsSectionHeader(L10n.Settings.appSection)
        }
    }

    @ViewBuilder
    var agentSettingsSection: some View {
        Section {
            defaultWorkspaceMountModePicker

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
                    .foregroundColor(BurinColors.textMuted)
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

            // Prompt-injection defense posture
            SecurityModePicker()
                .settingsSearchAnchor(SettingsRow.promptInjectionDefense)

            GuardModelSettingsPanel(store: guardModelSettings, projectRoot: conversation.projectRoot)
                .settingsSearchAnchor(SettingsRow.protectionModels)

            SettingsToggle(
                SettingsRegistry.enableWebTools,
                title: SettingsL10n.Agent.enableWebTools,
                subtitle: SettingsL10n.Agent.enableWebToolsHelp,
                isOn: Binding(
                    get: { SettingsRegistry.bool(for: SettingsRegistry.enableWebTools) },
                    set: { UserDefaults.standard.set($0, forKey: SettingsRegistry.enableWebTools.key) }
                )
            )

            siblingProjectDetectionRows
        } header: {
            SettingsSectionHeader(SettingsL10n.Agent.approvalsAndSafety)
        }

        Section {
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
                    .foregroundColor(BurinColors.textMuted)
            }
            .onChange(of: inputSubmitMode) { _, newValue in
                UserDefaults.standard.set(newValue.rawValue, forKey: "burin_inputSubmitMode")
            }
            .settingsSearchAnchor(SettingsRow.sendShortcut)

            RewindSettingsRow()

            SettingsControlRow(
                CatalogCopyL10n.text(SettingsRegistry.sessionNames.title),
                help: CatalogCopyL10n.text(SettingsRegistry.sessionNames.help)
            ) {
                Picker(CatalogCopyL10n.text(SettingsRegistry.sessionNames.title), selection: $sessionTitleMode) {
                    Text(SettingsL10n.Agent.nameSessionsFromWork).tag(SessionTitleMode.smart)
                    Text(SettingsL10n.Agent.nameSessionsOnDevice).tag(SessionTitleMode.instant)
                    Text(SettingsL10n.Agent.useFirstLine).tag(SessionTitleMode.off)
                }
                .pickerStyle(.menu)
                .settingsPicker()
                .onChange(of: sessionTitleMode) { _, mode in
                    _ = try? SessionTitleSettings.update { $0.mode = mode }
                }
            }
            .settingsSearchAnchor(SettingsRegistry.sessionNames)

            if sessionTitleMode == .instant {
                onDeviceTitleStatus
                    .onAppear { onDeviceText.refreshAvailability() }
            }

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

            SettingsControlRow(SettingsRow.maxAgentSteps.title, help: SettingsRow.maxAgentSteps.help) {
                Picker(SettingsRow.maxAgentSteps.title, selection: Binding(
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
                .settingsPicker()
            }
            .settingsSearchAnchor(SettingsRow.maxAgentSteps)

            SpendingLimitSettingsRow()
        } header: {
            SettingsSectionHeader(SettingsL10n.Agent.workingWithTheAgent)
        }

        Section {
            SettingsToggle(.inlineSuggestions, isOn: $enableGhostText)
            .onChange(of: enableGhostText) { _, newValue in
                UserDefaults.standard.set(newValue, forKey: "enableGhostText")
            }

            // Ghost text provider picker (only shown when ghost text is enabled)
            if enableGhostText {
                SettingsControlRow(SettingsL10n.Agent.ghostTextProvider) {
                    Picker(SettingsL10n.Agent.ghostTextProvider, selection: $ghostTextProvider) {
                        ForEach(LLMProviderType.allCases, id: \.rawValue) { provider in
                            Text(provider.rawValue).tag(provider)
                        }
                    }
                    .pickerStyle(.menu)
                    .settingsPicker()
                    .onChange(of: ghostTextProvider) { _, newValue in
                        UserDefaults.standard.set(newValue.rawValue, forKey: CompletionModelSettings.providerDefaultsKey)
                    }
                }

                SettingsControlRow(SettingsL10n.Agent.ghostTextModel) {
                    TextField(
                        CompletionModelSettings.defaultModel, text: $ghostTextModel,
                        prompt: Text(CompletionModelSettings.defaultModel).foregroundStyle(.secondary)
                    )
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

                SettingsControlRow(
                    SettingsL10n.Agent.ghostTextDisabledLanguages,
                    help: SettingsL10n.Agent.ghostTextDisabledLanguagesHelp
                ) {
                    TextField("markdown, json", text: $ghostTextDisabledLanguages, prompt: Text("markdown, json").foregroundStyle(.secondary))
                        .textFieldStyle(.burin)
                        .onSubmit {
                            CompletionModelSettings.saveDisabledLanguagesText(ghostTextDisabledLanguages)
                        }
                        .onChange(of: ghostTextDisabledLanguages) { _, newValue in
                            CompletionModelSettings.saveDisabledLanguagesText(newValue)
                        }
                }

                inlineCompletionPolicyRows
                inlineCompletionPrivacyBadge
                ghostTextTelemetryRow
            }

            SettingsToggle(
                .inlineSuggestionHistory,
                isOn: Binding(
                    get: { InlineCompletionPolicy.trustEmitEnabled() },
                    set: { InlineCompletionPolicy.setTrustEmitEnabled($0) }
                )
            )
            .disabled(!enableGhostText)
        } header: {
            SettingsSectionHeader(SettingsL10n.Agent.codeSuggestions)
        }

        Section {
            VStack(alignment: .leading, spacing: 6) {
                SettingsControlRow(SettingsRow.defaultShell.title) {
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
                    .settingsPicker()
                }

                if let unavailable = shellCatalog.unavailableConfiguredShell {
                    Text("Configured shell unavailable: \(unavailable.path). Burin will use \(ShellPathResolver.preferredShell()).")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.warning)
                }
            }
            .settingsSearchAnchor(SettingsRow.defaultShell)

            SettingsToggle(
                .reuseLastDebugPrompt,
                isOn: Binding(
                    get: { UserDefaults.standard.bool(forKey: "burin_debugReuseLastPrompt") },
                    set: { UserDefaults.standard.set($0, forKey: "burin_debugReuseLastPrompt") }
                )
            )

            SettingsToggle(
                .allowBreakpointsInAnyFile,
                isOn: Binding(
                    get: { UserDefaults.standard.bool(forKey: BreakpointSupportPolicy.allowAnyFileDefaultsKey) },
                    set: { UserDefaults.standard.set($0, forKey: BreakpointSupportPolicy.allowAnyFileDefaultsKey) }
                )
            )
        } header: {
            SettingsSectionHeader(SettingsL10n.Agent.commandsAndDebugging)
        }

        Section {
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
        } header: {
            SettingsSectionHeader(SettingsRow.aiProjectCreation.section)
        }
    }

    // MARK: - Command Preapprovals

    var commandAllowlistSection: some View {
        Section {
            // Allowlist editor
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(SettingsL10n.Agent.allowedCommandExecutables)
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                        .foregroundColor(BurinColors.textMuted)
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
                    .background(BurinColors.surfaceSubtle)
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
        } header: {
            SettingsSectionHeader(
                SettingsRow.commandPreapprovals.title,
                help: SettingsRow.commandPreapprovals.help,
                anchor: .row(.commandPreapprovals)
            )
        }
    }

    @ViewBuilder
    private var siblingProjectDetectionRows: some View {
        Group {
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

            SettingsControlRow(String(localized: "Minimum name length")) {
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
                .foregroundColor(BurinColors.textMuted)
        }
        .onChange(of: defaultWorkspaceMountMode) { _, newValue in
            DefaultWorkspaceMountModeSettings.set(newValue)
        }
        .settingsSearchAnchor(SettingsRegistry.defaultWorkspaceMountMode)
    }

    @ViewBuilder
    private var inlineCompletionPolicyRows: some View {
        Group {
            SettingsControlRow(SettingsL10n.Agent.inlineCompletionLatencyBudget) {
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

            SettingsControlRow(SettingsL10n.Agent.inlineCompletionCostCap) {
                TextField(
                    "0 (no cap)",
                    value: Binding(
                        get: { InlineCompletionPolicy.costCapPer1kUSD() },
                        set: { InlineCompletionPolicy.setCostCapPer1kUSD($0) }
                    ),
                    format: .number.precision(.fractionLength(0...4)),
                    prompt: Text("0 (no cap)").foregroundStyle(.secondary)
                )
                .textFieldStyle(.burin)
                .frame(maxWidth: 120)
                Text("USD / 1,000 suggestions")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            }

            SettingsControlRow(SettingsL10n.Agent.inlineCompletionReplayMode) {
                Picker(
                    SettingsL10n.Agent.inlineCompletionReplayMode,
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
                .settingsPicker()
            }

            Text(SettingsL10n.Agent.inlineCompletionPolicyHelp)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
        }
    }

    @ViewBuilder
    private var inlineCompletionPrivacyBadge: some View {
        let route = CompletionModelSettings.route()
        let isLocal = InlineCompletionPolicy.isLocalProvider(route.provider)
        HStack(spacing: 8) {
            Image(systemName: isLocal ? "lock.shield" : "globe")
                .foregroundColor(isLocal ? BurinColors.success : BurinColors.warning)
            Text(isLocal
                ? SettingsL10n.Agent.inlineCompletionPrivacyLocal
                : String(format: SettingsL10n.Agent.inlineCompletionPrivacyRemoteFormat, route.provider.rawValue))
                .font(.burin(BurinFontSize.label))
                .foregroundColor(isLocal ? .secondary : BurinColors.warning)
        }
    }

    private var ghostTextTelemetryRow: some View {
        let stats = ghostTextTelemetry.snapshot
        return VStack(alignment: .leading, spacing: 6) {
            Text(SettingsL10n.Agent.ghostTextTelemetry)
                .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), alignment: .leading)], alignment: .leading, spacing: BurinSpacing.sm) {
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
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), alignment: .leading)], alignment: .leading, spacing: BurinSpacing.sm) {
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
            SettingsControlRow(SettingsRow.conversationLanguage.title, help: SettingsRow.conversationLanguage.help) {
                Picker(SettingsRow.conversationLanguage.title, selection: $conversationLanguage) {
                    ForEach(ConversationLanguage.allCases, id: \.self) { lang in
                        Text(conversationLanguageRowLabel(lang)).tag(lang)
                    }
                }
                .pickerStyle(.menu)
                .settingsPicker()
                .onChange(of: conversationLanguage) { _, newValue in
                    let needsRestart = ConversationLanguagePreference.save(newValue)
                    conversationLanguageRestartHintVisible = needsRestart && newValue != .system
                }
            }

            if conversationLanguageRestartHintVisible {
                Text(SettingsL10n.Agent.restartRequiredForUI)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.textMuted)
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
