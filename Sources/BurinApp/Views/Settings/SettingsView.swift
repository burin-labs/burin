//
//  SettingsView.swift
//  burin
//
//  Settings panel: theme, font, API keys, model selection, user rules
//

import SwiftUI
import BurinCore

enum SettingsDestination: Equatable {
    case defaultSettings
    case apiKeys
    case privacy
    case setting(SettingDescriptor)

    var tab: SettingsView.SettingsTab {
        switch self {
        case .defaultSettings: .agent
        case .apiKeys: .models
        case .privacy: .privacy
        case .setting(let descriptor): .init(category: descriptor.category)
        }
    }

    var rowID: String? {
        switch self {
        case .defaultSettings, .privacy: nil
        case .apiKeys: SettingsRow.apiKeys.rawValue
        case .setting(let descriptor): descriptor.rowID
        }
    }

    var anchor: UnitPoint {
        self == .apiKeys ? .top : .center
    }
}

struct SettingsView: View {
    @ObservedObject var themeManager: ThemeManager
    @ObservedObject var secrets: SecretsManager
    @ObservedObject var modelRegistry: ModelRegistry
    @ObservedObject var conversation: ConversationManager
    @Environment(\.dismiss) var dismiss

    @State var anthropicKeyInput: String = ""
    @State var openAIKeyInput: String = ""
    @State var openRouterKeyInput: String = ""
    @State var vercelAIGatewayKeyInput: String = ""
    @State var huggingFaceKeyInput: String = ""
    @State var togetherAIKeyInput: String = ""
    @State var localLLMBaseURLInput: String = ""
    @State var localLLMModelInput: String = ""
    @State var localLLMDiscoveredModels: [LocalLLMSettings.RemoteModel] = []
    @State var showAnthropicKey: Bool = false
    @State var showOpenAIKey: Bool = false
    @State var showOpenRouterKey: Bool = false
    @State var showVercelAIGatewayKey: Bool = false
    @State var showHuggingFaceKey: Bool = false
    @State var showTogetherAIKey: Bool = false
    @State var githubTokenInput: String = ""
    @State var showGitHubToken: Bool = false
    @State var credentialReadiness: [String: HarnLLMEnvironment.CredentialReadiness] = [:]
    @State var providerNotice: (provider: LLMProviderType, message: String)?
    @State var healthStatuses: [String: HealthcheckResult] = [:]
    @State var healthcheckRunning: Bool = false
    @State var dataControlsPreview: HarnInferenceAdmissionSnapshot?
    @State var dataControlsProfileUnreadable = false
    @ObservedObject var privacyStore = PrivacyProfileStore.shared
    @State var rulesText: String = ""
    @StateObject var keybindingsManager = KeybindingsManager.shared
    @StateObject var mcpStore = MCPConfigStore.shared
    @StateObject var mcpConnections = MCPConnectionService.shared
    @State var autoToolUse: Bool = UserDefaults.standard.bool(forKey: "burin_autoToolUse")
    @State var diffReviewStyle: String = UserDefaults.standard.string(forKey: "burin_diffReviewStyle") ?? DiffReviewStyle.defaultStyle.rawValue
    @State var enableGhostText: Bool = UserDefaults.standard.bool(forKey: "enableGhostText")
    @State var ghostTextProvider: LLMProviderType = CompletionModelSettings.provider()
    @State var ghostTextModel: String = CompletionModelSettings.modelID()
    @State var ghostTextDisabledLanguages: String = CompletionModelSettings.disabledLanguagesText()
    @StateObject var ghostTextTelemetry = GhostTextTelemetry.shared
    @StateObject var ambientAdvisorTelemetry = AmbientAdvisorTelemetry.shared
    @State var selectedSettingsTab: SettingsTab = .agent
    let initialDestination: SettingsDestination
    @State var settingsSearchQuery: String = ""
    @State var settingsSearchSelection = SettingsSearchSelection(
        query: "",
        hits: [],
        selectedIndex: 0,
        highlightedRowID: nil
    )
    @State var settingsHighlightToken = 0
    @State var hoveredSidebarTab: SettingsTab?
    @FocusState var isSettingsSearchFieldFocused: Bool
    let settingsSearchIndex = SettingsSearchCorpus.makeIndex()
    @State var editingMCPServer: MCPServerConfig?
    @State var showMCPEditor: Bool = false
    @State var selectedMCPCatalogServerName: String = ""
    @State var connectorCredentialInputs: [String: String] = [:]
    @StateObject var formatterService = FormatterService.shared
    @StateObject var autoSaveService = AutoSaveService.shared
    @StateObject var commandAllowlist = CommandAllowlistStore.shared
    @State var commandAllowlistText: String = CommandAllowlistStore.shared.allowedCommands.joined(separator: "\n")
    @StateObject var costTracker = CostTracker.shared
    @StateObject var onDeviceText = OnDeviceTextService.shared
    @AppStorage(SettingsRegistry.sessionTranscriptFormat.key) var sessionTranscriptFormat: AgentSessionsPane.RenderMode = .markdown
    @State var autoGenerateTitles: Bool = ConversationTitleSupport.autoGenerateTitlesEnabled()
    @AppStorage(SitrepSettings.enabledDefaultsKey) var sitrepEnabled: Bool = true
    @AppStorage(BurinOTelSettings.enabledDefaultsKey) var otelEnabled: Bool = false
    @AppStorage(BurinOTelSettings.endpointDefaultsKey) var otelEndpoint: String = ""
    @AppStorage(BurinOTelSettings.serviceNameDefaultsKey) var otelServiceName: String = ""
    @State var showResetSessionConfirm = false
    @State var showResetAllTimeConfirm = false
    @State var recordingAction: KeybindingAction?
    @State var keyRecordMonitor: Any?
    @State var layoutPreference: LayoutPreference = LayoutPreference.load()
    @State var themeIOErrorMessage: String?
    @State var agentModeEnabled: Bool = SettingsRegistry.bool(for: SettingsRegistry.agentModeEnabled)
    @State var ambientAdvisorEnabled: Bool = AmbientAdvisorSettings.isEnabled()
    @AppStorage(DispatcherModeSettings.enabledDefaultsKey) var dispatcherModeEnabled: Bool = false
    @State var approvalMode: ApprovalMode = ApprovalMode.persisted(
        UserDefaults.standard.string(forKey: "burin_approvalMode")
    )
    @State var conversationLanguage: ConversationLanguage = ConversationLanguagePreference.load()
    @State var conversationLanguageRestartHintVisible: Bool = false
    @State var defaultWorkspaceMountMode: MountMode = DefaultWorkspaceMountModeSettings.load()
    @State var siblingProjectDetectionEnabled: Bool = SiblingProjectDetectionSettings.load().enabled
    @State var siblingProjectDetectionThreshold: Int = SiblingProjectDetectionSettings.load().minimumNameLength
    @State var inputSubmitMode: InputSubmitMode = InputSubmitMode.current
    @StateObject var editorProfileManager = EditorProfileManager.shared
    @StateObject var ruleEngineSettings = RuleEngineSettingsStore.shared
    @StateObject var scanner = EnvironmentScanner.shared
    @StateObject var accessibilityPreferences = AccessibilityPreferences()
    @StateObject var guardModelSettings = GuardModelSettingsStore()
    @State var ruleEngineEnabled: Bool = true
    @State var ruleEngineRuleDirsText: String = ""
    @State var ruleEngineRulePacksText: String = ""
    @State var ruleEngineSaveMessage: String?

    init(
        themeManager: ThemeManager,
        secrets: SecretsManager,
        modelRegistry: ModelRegistry,
        conversation: ConversationManager,
        destination: SettingsDestination = .defaultSettings
    ) {
        self.themeManager = themeManager
        self.secrets = secrets
        self.modelRegistry = modelRegistry
        self.conversation = conversation
        self.initialDestination = destination
        _selectedSettingsTab = State(initialValue: destination.tab)
    }

    enum SettingsTab: String, CaseIterable {
        case agent
        case models
        case editor
        case appearance
        case accessibility
        case tools
        case permissions
        case skillTrust
        case userProfile
        case keyboard
        case environment
        case notifications
        case privacy
        case telemetry
        case advanced

        /// Compact single-line label shown in the settings sidebar.
        var title: String {
            switch self {
            case .agent: return L10n.Settings.agent
            case .models: return L10n.Settings.modelsAndKeys
            case .editor: return L10n.Settings.editor
            case .appearance: return L10n.Settings.appearance
            case .accessibility: return String(localized: "Accessibility")
            case .tools: return L10n.Settings.tools
            case .permissions: return L10n.Settings.permissions
            case .skillTrust: return L10n.Settings.skillTrust
            case .userProfile: return SettingsL10n.UserProfile.sidebarTitle
            case .keyboard: return L10n.Settings.keyboardShortcuts
            case .environment: return L10n.Settings.environment
            case .notifications: return SettingsL10n.Notifications.tabTitle
            case .privacy: return SettingsL10n.Privacy.tabTitle
            case .telemetry: return L10n.Settings.telemetry
            case .advanced: return L10n.Settings.advanced
            }
        }

        /// Title rendered above the destination's page content.
        var pageTitle: String {
            switch self {
            case .userProfile: return SettingsL10n.UserProfile.pageTitle
            default: return title
            }
        }

        /// Full name for VoiceOver and tooltips when the sidebar label truncates.
        var accessibleName: String {
            switch self {
            case .userProfile: return SettingsL10n.UserProfile.accessibleName
            default: return title
            }
        }

        var icon: String {
            switch self {
            case .agent: return "hammer"
            case .editor: return "doc.text"
            case .models: return "cpu"
            case .tools: return "wrench.and.screwdriver"
            case .permissions: return "lock.shield"
            case .skillTrust: return "checkmark.shield"
            case .userProfile: return "brain.head.profile"
            case .keyboard: return "keyboard"
            case .appearance: return "paintbrush"
            case .accessibility: return "accessibility"
            case .environment: return "square.grid.2x2"
            case .notifications: return "bell.badge"
            case .privacy: return "hand.raised"
            case .telemetry: return "waveform.path.ecg"
            case .advanced: return "slider.horizontal.3"
            }
        }

        init(category: SettingCategory) {
            guard let tab = Self(rawValue: category.rawValue) else {
                preconditionFailure("Setting category \(category.rawValue) has no settings tab")
            }
            self = tab
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text(L10n.Settings.title)
                    .font(.headline)
                Spacer()
                                Button(action: { dismiss() }, label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.burin(BurinFontSize.title))
                        .foregroundColor(.gray)
                })
                .buttonStyle(PlainButtonStyle())
                .plainButtonHover()
                .keyboardShortcut(.cancelAction)
                .help(L10n.Settings.close)
                .accessibilityLabel(L10n.Settings.close)
            }
            .padding()
            .background(Color(nsColor: .controlBackgroundColor))

            PanelBoundaryDivider()

            HStack(spacing: 0) {
                settingsSidebar
                    .frame(width: max(SettingsSidebarLabelMetrics.sidebarWidth, 260))
                    .background(Color(nsColor: .controlBackgroundColor).opacity(0.72))

                PanelBoundaryDivider()

                settingsDetailPane
            }
        }
        .frame(width: 1040, height: 720)
        .background(.ultraThinMaterial)
        .tint(BurinColors.accent)
        .onExitCommand {
            if settingsSearchSelection.isSearching {
                clearSettingsSearch(restoreFocus: true)
            } else {
                dismiss()
            }
        }
        .onAppear {
            syncSettingsInputsFromStores()
            Task {
                await secrets.reloadFromCredentialBridge()
                syncSettingsInputsFromStores()
                mcpStore.loadFromConfigFile(projectRoot: conversation.projectRoot)
                await mcpConnections.refreshStatuses()
                await mcpConnections.refreshCatalog(projectRoot: conversation.projectRoot)
                await mcpConnections.refreshConnectorRecovery(projectRoot: ProjectStateManager.shared.projectRoot)
            }
        }
        .onChange(of: settingsSearchQuery) { _, newValue in
            refreshSettingsSearchSelection(query: newValue)
        }
        .background {
            // Settings-local Cmd+K focuses search without claiming the IDE's
            // global command palette (Cmd+P / Cmd+Shift+P) when Settings is closed.
            Button("Focus settings search") {
                isSettingsSearchFieldFocused = true
            }
            .keyboardShortcut("k", modifiers: .command)
            .opacity(0.001)
            .accessibilityHidden(true)
        }
        .preferredColorScheme(themeManager.colorScheme.swiftUIColorScheme)
    }

    private func syncSettingsInputsFromStores() {
        refreshCredentialReadiness()
        anthropicKeyInput = secrets.anthropicAPIKey
        openAIKeyInput = secrets.openAIAPIKey
        openRouterKeyInput = secrets.openRouterAPIKey
        vercelAIGatewayKeyInput = secrets.vercelAIGatewayAPIKey
        huggingFaceKeyInput = secrets.huggingFaceAPIKey
        togetherAIKeyInput = secrets.togetherAIAPIKey
        githubTokenInput = secrets.githubToken
        localLLMBaseURLInput = LocalLLMSettings.configuredBaseURL() ?? ""
        localLLMModelInput = LocalLLMSettings.configuredModelID() ?? ""
        localLLMDiscoveredModels = LocalLLMSettings.loadDiscoveredModels()
        rulesText = conversation.userRules
        ambientAdvisorEnabled = AmbientAdvisorSettings.isEnabled()
        ruleEngineSettings.load(projectRoot: conversation.projectRoot)
        ruleEngineEnabled = ruleEngineSettings.settings.enabled
        ruleEngineRuleDirsText = ruleEngineSettings.ruleDirsText
        ruleEngineRulePacksText = ruleEngineSettings.rulePacksText
    }

    @ViewBuilder
    var settingsContent: some View {
        switch selectedSettingsTab {
        case .agent:
            agentSettingsSection
            commandAllowlistSection
            ProjectChecksSection(projectRoot: conversation.projectRoot)
            userRulesSection
        case .models:
            modelSection
            apiKeysSection
        case .editor:
            editorProfileSection
            editorFeaturesSection
            FileBlurbSettingsView()
            ruleEngineSection
            autoSaveSection
            formatterSection
        case .appearance:
            appearanceSection
            customThemesSection
            fontSection
        case .accessibility:
            accessibilitySection
        case .tools:
            mcpServersSection
            HarnSkillsSection(projectRoot: conversation.projectRoot)
        case .permissions:
            PermissionsAllowlistView(projectRoot: conversation.projectRoot)
            ActivityHistoryView()
        case .skillTrust:
            SkillTrustRegistryView(projectRoot: conversation.projectRoot)
        case .userProfile:
            UserProfileEditorView(projectRoot: conversation.projectRoot)
        case .keyboard:
            keybindingsSection
        case .environment:
            environmentSection
        case .notifications:
            notificationsSection
        case .privacy:
            VStack(alignment: .leading, spacing: 12) {
                Text(SettingsRow.modelRequestDestinations.title)
                    .font(.system(.headline))
                    .foregroundColor(BurinColors.accent)
                PrivacyInferenceChoicesView(store: .shared)
            }
            .settingsSectionCard()
            .settingsSearchAnchor(SettingsRow.modelRequestDestinations)
            LocalHistoryPrivacySettingsView(conversation: conversation)
        case .telemetry:
            telemetrySection
        case .advanced:
            developerSection
            runtimeEnvironmentSection
            usageCostsSection
            aboutSection
        }
    }
}

/// Segmented settings control whose visual label is an explicit heading, not the
/// Picker's reserved label slot. Uses a real title + `labelsHidden()` so the
/// control aligns with the heading's leading edge while VoiceOver still hears
/// the accessible name.
struct SettingsLabeledSegmentedPicker<SelectionValue: Hashable, Content: View, Footer: View>: View {
    let title: String
    let help: String?
    @Binding var selection: SelectionValue
    @ViewBuilder let content: () -> Content
    @ViewBuilder let footer: () -> Footer

    init(
        title: String,
        help: String? = nil,
        selection: Binding<SelectionValue>,
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder footer: @escaping () -> Footer
    ) {
        self.title = title
        self.help = help
        self._selection = selection
        self.content = content
        self.footer = footer
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.burin(BurinFontSize.bodyLarge, weight: .medium))

            if let help {
                Text(help)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.gray)
            }

            Picker(title, selection: $selection) {
                content()
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(title)

            footer()
        }
    }
}

extension SettingsLabeledSegmentedPicker where Footer == EmptyView {
    init(
        title: String,
        help: String? = nil,
        selection: Binding<SelectionValue>,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.init(
            title: title,
            help: help,
            selection: selection,
            content: content,
            footer: { EmptyView() }
        )
    }
}
