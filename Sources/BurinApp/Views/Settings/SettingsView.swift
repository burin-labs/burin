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
    case spendingLimit
    case setting(SettingDescriptor)

    var tab: SettingsView.SettingsTab {
        switch self {
        case .defaultSettings: .general
        case .apiKeys: .models
        case .privacy: .permissions
        case .spendingLimit: .agent
        case .setting(let descriptor): .init(rowID: descriptor.rowID, category: descriptor.category)
        }
    }

    var rowID: String? {
        switch self {
        case .defaultSettings: nil
        case .privacy: SettingsRow.modelRequestDestinations.rawValue
        case .apiKeys: SettingsRow.apiKeys.rawValue
        case .spendingLimit: SettingsRow.spendingLimit.rawValue
        case .setting(let descriptor): descriptor.rowID
        }
    }

    var anchor: UnitPoint {
        self == .apiKeys || self == .privacy ? .top : .center
    }
}

struct SettingsView: View {
    @ObservedObject var themeManager: ThemeManager
    @ObservedObject var secrets: SecretsManager
    @ObservedObject var modelRegistry: ModelRegistry
    @ObservedObject var conversation: ConversationManager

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
    @StateObject var keyGuard = SavedKeyGuard(credentials: BurinCredentialClient.shared)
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
    @State var sessionTitleMode = SessionTitleSettings.load().mode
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
    @StateObject var editorFeatures = EditorFeatureSettings.shared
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

    /// Pages of the window. A setting keeps its registry category; this decides which
    /// page shows it.
    enum SettingsTab: String, CaseIterable {
        case general
        case agent
        case models
        case editor
        case appearance
        case tools
        case permissions
        case advanced

        var title: String {
            switch self {
            case .general: return L10n.Settings.general
            case .agent: return L10n.Settings.agent
            case .models: return L10n.Settings.modelsAndKeys
            case .editor: return L10n.Settings.editor
            case .appearance: return L10n.Settings.appearanceAndAccessibility
            case .tools: return L10n.Settings.toolsAndSkills
            case .permissions: return L10n.Settings.permissionsAndPrivacy
            case .advanced: return L10n.Settings.advanced
            }
        }

        var icon: String {
            switch self {
            case .general: return "gearshape"
            case .agent: return "hammer"
            case .models: return "cpu"
            case .editor: return "doc.text"
            case .appearance: return "paintbrush"
            case .tools: return "wrench.and.screwdriver"
            case .permissions: return "lock.shield"
            case .advanced: return "slider.horizontal.3"
            }
        }

        init(category: SettingCategory) {
            switch category {
            case .notifications, .keyboard: self = .general
            case .agent, .userProfile: self = .agent
            case .models: self = .models
            case .editor: self = .editor
            case .appearance, .accessibility: self = .appearance
            case .tools, .skillTrust: self = .tools
            case .permissions, .privacy, .telemetry: self = .permissions
            case .environment, .advanced: self = .advanced
            }
        }

        /// The page that shows one row. A few rows sit apart from their category.
        init(rowID: String, category: SettingCategory) {
            switch SettingsRow(rawValue: rowID) {
            case .conversationLanguage, .showWelcomeTips, .about: self = .general
            default: self.init(category: category)
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            settingsSidebar
                .frame(width: SettingsSidebarLabelMetrics.sidebarWidth)
                .background(BurinColors.surfaceChrome)

            PanelBoundaryDivider()

            settingsDetailPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 720, idealWidth: 900, minHeight: 480, idealHeight: 640)
        .background(BurinColors.appBackground)
        .tint(BurinColors.accent)
        .onExitCommand {
            // The window closes with its own controls; Escape only leaves a search.
            if settingsSearchSelection.isSearching {
                clearSettingsSearch(restoreFocus: true)
            }
        }
        .onAppear {
            syncSettingsInputsFromStores()
            Task {
                await secrets.reloadFromCredentialBridge()
                syncSettingsInputsFromStores()
                mcpStore.showServers(of: conversation.projectRoot)
                await mcpConnections.refreshStatuses(projectRoot: conversation.projectRoot)
                await mcpConnections.refreshCatalog(projectRoot: conversation.projectRoot)
                await mcpConnections.refreshConnectorRecovery(projectRoot: conversation.projectRoot)
            }
        }
        .asksBeforeReplacingSavedKey(keyGuard)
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
        .preferredColorScheme(themeManager.activeScheme.swiftUIColorScheme)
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
    func settingsContent(for tab: SettingsTab) -> some View {
        switch tab {
        case .general:
            appSection
            notificationsSection
            keybindingsSection
            aboutSection
        case .agent:
            agentSettingsSection
            commandAllowlistSection
            ProjectChecksSection(projectRoot: conversation.projectRoot)
            userRulesSection
            UserProfileEditorView(projectRoot: conversation.projectRoot)
        case .models:
            modelSection
            apiKeysSection
            ollamaSection
        case .editor:
            editorFeaturesSection
            FileBlurbSettingsView()
            ruleEngineSection
            autoSaveSection
            formatterSection
        case .appearance:
            appearanceSection
            customThemesSection
            fontSection
            accessibilitySection
        case .tools:
            mcpServersSection
            HarnSkillsSection(projectRoot: conversation.projectRoot)
            SkillTrustRegistryView(projectRoot: conversation.projectRoot)
        case .permissions:
            PermissionsAllowlistView(projectRoot: conversation.projectRoot)
            Section {
                PrivacyInferenceChoicesView(store: .shared)
            } header: {
                SettingsSectionHeader(
                    SettingsRow.modelRequestDestinations.title,
                    anchor: .row(.modelRequestDestinations)
                )
            }
            LocalHistoryPrivacySettingsView(conversation: conversation)
            telemetrySection
            ActivityHistoryView()
        case .advanced:
            developerSection
            runtimeEnvironmentSection
            environmentSection
            usageCostsSection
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
                    .foregroundColor(BurinColors.textMuted)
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
