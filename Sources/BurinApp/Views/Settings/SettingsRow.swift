//
//  SettingsRow.swift
//  BurinApp
//
//  Catalog of visible Settings rows that have no SettingsRegistry descriptor.
//  Each case owns the copy its row shows, and Settings search indexes that
//  same copy, so a row's label and its searchable text cannot drift.
//

import BurinCore
import Foundation

/// Where a Settings row scrolls to and highlights from a search result.
enum SettingsAnchor: Equatable {
    case setting(SettingDescriptor)
    case row(SettingsRow)

    var rowID: String {
        switch self {
        case .setting(let descriptor): descriptor.rowID
        case .row(let row): row.rawValue
        }
    }
}

struct SettingsRowCopy {
    let category: SettingCategory
    /// Breadcrumb middle segment; the category's name when the row has no heading.
    var section: String?
    let title: String
    var help: String = ""
    var synonyms: [String] = []
    var valueLabels: [String] = []
}

enum SettingsRow: String, CaseIterable {
    // Agent
    case showWelcomeTips = "agent.show-welcome-tips"
    case reuseLastDebugPrompt = "agent.reuse-last-debug-prompt"
    case allowBreakpointsInAnyFile = "agent.allow-breakpoints-in-any-file"
    case approvalMode = "agent.approval-mode"
    case promptInjectionDefense = "agent.prompt-injection-defense"
    case protectionModels = "agent.prompt-injection-models"
    case diffReviewStyle = "agent.diff-review-style"
    case sendShortcut = "agent.send-shortcut"
    case siblingProjectDetection = "agent.sibling-project-detection"
    case conversationLanguage = "agent.conversation-language"
    case inlineSuggestions = "agent.inline-suggestions"
    case inlineSuggestionHistory = "agent.inline-suggestion-history"
    case defaultShell = "agent.default-shell"
    case maxAgentSteps = "agent.max-agent-steps"
    case aiProjectCreation = "agent.ai-project-creation"
    case autoUpdateSkills = "agent.auto-update-skills"
    case proactiveEnvironmentSuggestions = "agent.proactive-environment-suggestions"
    case showEstimatedTokenCost = "agent.show-estimated-token-cost"
    case showExactUSD = "agent.show-exact-usd"
    case commandPreapprovals = "agent.command-preapprovals"
    case projectChecks = "agent.project-checks"
    case userRules = "agent.user-rules"
    // Models & keys
    case apiKeys = "api-keys"
    case localModelServer = "models.local-model-server"
    // Editor
    case showMinimap = "editor.show-minimap"
    case showRunConfigurations = "editor.show-run-configurations"
    case fileCaptionModel = "editor.file-caption-model"
    case liveRuleDiagnostics = "editor.live-rule-diagnostics"
    case keepRecoveryCopies = "editor.keep-recovery-copies"
    case formatOnSave = "editor.format-on-save"
    case autoCloseBrackets = "editor.auto-close-brackets"
    case trimTrailingWhitespace = "editor.trim-trailing-whitespace"
    case indentation = "editor.indentation"
    case languageFormatters = "editor.language-formatters"
    // Appearance
    case statusLineDetail = "appearance.status-line-detail"
    case fileTreePosition = "appearance.file-tree-position"
    case aiPanelPosition = "appearance.ai-panel-position"
    case customThemes = "appearance.custom-themes"
    case editorFontSize = "appearance.editor-font-size"
    // Accessibility
    case reduceMotion = "accessibility.reduce-motion"
    case screenReaderAgentOutput = "accessibility.screen-reader-agent-output"
    case singleHandInput = "accessibility.single-hand-input"
    case fontScaling = "accessibility.font-scaling"
    case assistiveCommands = "accessibility.assistive-commands"
    // Tools, permissions, and per-tab sections
    case mcpServers = "tools.mcp-servers"
    case harnSkills = "tools.harn-skills"
    case permissionRules = "permissions.rules"
    case activityHistory = "permissions.activity"
    case skillTrust = "skill-trust.registry"
    case learnedPreferences = "user-profile.learned-preferences"
    case keyboardShortcuts = "keyboard.shortcuts"
    case developmentEnvironment = "environment.development-tools"
    // Notifications
    case notifyTurnComplete = "notifications.turn-complete"
    case notifyNeedsInput = "notifications.needs-input"
    case notifyFailed = "notifications.failed"
    case notifyDesktop = "notifications.desktop"
    case notifySound = "notifications.sound"
    // Privacy
    case modelRequestDestinations = "privacy.model-request-destinations"
    // Advanced
    case debugMode = "advanced.debug-mode"
    case dispatcherMode = "advanced.dispatcher-mode"
    case agentTestbench = "advanced.agent-testbench"
    case showPersonas = "advanced.show-personas"
    case runtimeEnvironment = "advanced.runtime-environment"
    case showCostInChat = "advanced.show-cost-in-chat"
    case showUsageInComposer = "advanced.show-usage-in-composer"
    case endOfTurnSummary = "advanced.end-of-turn-summary"
    case about = "advanced.about"

    var category: SettingCategory { copy.category }
    var section: String { copy.section ?? copy.category.displayName }
    /// The label the row shows, exactly as rendered.
    var title: String { copy.title }
    /// The row's subtitle or help line; empty when the row shows none.
    var help: String { copy.help }

    var searchItem: SettingsSearchItem {
        let copy = copy
        return SettingsSearchItem(
            rowID: rawValue,
            category: copy.category,
            section: Self.plainTitle(copy.section ?? copy.category.displayName),
            title: Self.plainTitle(copy.title),
            help: copy.help,
            synonyms: copy.synonyms.map(Self.plainTitle),
            valueLabels: copy.valueLabels
        )
    }

    /// Some catalog titles, such as "Default shell:", still end in a colon.
    static func plainTitle(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: ":").union(.whitespaces))
    }
}

private extension SettingsRow {
    static func editorFeatureCopy(_ feature: EditorFeature) -> SettingsRowCopy {
        SettingsRowCopy(category: .editor, section: SettingsL10n.EditorSettings.editorFeatures,
                        title: feature.title, help: feature.helpText)
    }

    /// One exhaustive table, so a new case cannot compile without its copy.
    var copy: SettingsRowCopy {
        let projectAndCost = SettingsL10n.Agent.projectAndCost
        switch self {
        case .showWelcomeTips:
            return SettingsRowCopy(category: .agent, title: SettingsL10n.Agent.showTipsOnWelcome)
        case .reuseLastDebugPrompt:
            return SettingsRowCopy(category: .agent, section: SettingsL10n.Agent.commandsAndDebugging, title: SettingsL10n.Agent.reuseLastDebugPrompt,
                                   help: SettingsL10n.Agent.reuseLastDebugPromptHelp)
        case .allowBreakpointsInAnyFile:
            return SettingsRowCopy(category: .agent, section: SettingsL10n.Agent.commandsAndDebugging, title: SettingsL10n.Agent.allowBreakpointsInAnyFile,
                                   help: SettingsL10n.Agent.allowBreakpointsInAnyFileHelp)
        case .approvalMode:
            return SettingsRowCopy(category: .agent, section: SettingsL10n.Agent.approvalsAndSafety, title: SettingsL10n.Agent.approvalMode,
                                   valueLabels: ApprovalMode.allCases.map(\.displayName))
        case .promptInjectionDefense:
            return SettingsRowCopy(category: .agent, section: SettingsL10n.Agent.approvalsAndSafety, title: String(localized: "Prompt-injection defense"),
                                   valueLabels: SecurityDetectionMode.allCases.map(SecurityModePicker.label(for:)))
        case .protectionModels:
            return SettingsRowCopy(
                category: .agent,
                section: SettingsL10n.Agent.approvalsAndSafety,
                title: String(localized: "Prompt-injection protection models"),
                help: String(localized: "Optional on-device models that check web pages and MCP tool results for instructions aimed at the agent. Used when Prompt-injection defense is set to Local ML."),
                synonyms: ["guard"]
            )
        case .diffReviewStyle:
            return SettingsRowCopy(category: .agent, section: SettingsL10n.Agent.workingWithTheAgent, title: SettingsL10n.Agent.diffReviewStyle,
                                   help: SettingsL10n.Agent.diffReviewStyleHelp,
                                   valueLabels: DiffReviewStyle.allCases.map(\.label))
        case .sendShortcut:
            return SettingsRowCopy(category: .agent, section: SettingsL10n.Agent.workingWithTheAgent, title: SettingsL10n.Agent.sendShortcut,
                                   valueLabels: InputSubmitMode.allCases.map(\.displayName))
        case .siblingProjectDetection:
            return SettingsRowCopy(
                category: .agent,
                section: SettingsL10n.Agent.approvalsAndSafety,
                title: String(localized: "Sibling-project detection"),
                help: String(localized: "Emit a scope reminder when a prompt names a sibling folder outside the current workspace."),
                synonyms: [String(localized: "Minimum name length")]
            )
        case .conversationLanguage:
            return SettingsRowCopy(category: .agent, title: SettingsL10n.Agent.conversationLanguage,
                                   help: SettingsL10n.Agent.conversationLanguageHelp)
        case .inlineSuggestions:
            return SettingsRowCopy(
                category: .agent,
                section: SettingsL10n.Agent.codeSuggestions,
                title: SettingsL10n.Agent.enableGhostText,
                help: SettingsL10n.Agent.enableGhostTextHelp,
                synonyms: [
                    "ghost text",
                    SettingsL10n.Agent.ghostTextProvider,
                    SettingsL10n.Agent.ghostTextModel,
                    SettingsL10n.Agent.ghostTextDisabledLanguages,
                    SettingsL10n.Agent.inlineCompletionLatencyBudget,
                    SettingsL10n.Agent.inlineCompletionCostCap,
                    SettingsL10n.Agent.inlineCompletionReplayMode
                ]
            )
        case .inlineSuggestionHistory:
            return SettingsRowCopy(category: .agent, section: SettingsL10n.Agent.codeSuggestions, title: SettingsL10n.Agent.inlineCompletionTrustEmit,
                                   help: SettingsL10n.Agent.inlineCompletionTrustEmitHelp)
        case .defaultShell:
            return SettingsRowCopy(category: .agent, section: SettingsL10n.Agent.commandsAndDebugging, title: SettingsL10n.Agent.defaultShell)
        case .maxAgentSteps:
            return SettingsRowCopy(category: .agent, section: SettingsL10n.Agent.workingWithTheAgent, title: SettingsL10n.Agent.maxAgentSteps,
                                   help: SettingsL10n.Agent.maxAgentStepsHelp)
        case .aiProjectCreation:
            return SettingsRowCopy(category: .agent, section: projectAndCost, title: SettingsL10n.Agent.aiProjectCreation,
                                   help: SettingsL10n.Agent.aiProjectCreationHelp)
        case .autoUpdateSkills:
            return SettingsRowCopy(category: .agent, section: projectAndCost, title: SettingsL10n.Agent.autoUpdateSkills,
                                   help: SettingsL10n.Agent.autoUpdateSkillsHelp)
        case .proactiveEnvironmentSuggestions:
            return SettingsRowCopy(category: .agent, section: projectAndCost,
                                   title: SettingsL10n.Agent.proactiveEnvSuggestions,
                                   help: SettingsL10n.Agent.proactiveEnvSuggestionsHelp)
        case .showEstimatedTokenCost:
            return SettingsRowCopy(category: .agent, section: projectAndCost,
                                   title: SettingsL10n.Agent.showEstimatedTokenCost,
                                   help: SettingsL10n.Agent.showEstimatedTokenCostHelp)
        case .showExactUSD:
            return SettingsRowCopy(category: .agent, section: projectAndCost, title: SettingsL10n.Agent.showExactUSD,
                                   help: SettingsL10n.Agent.showExactUSDHelp)
        case .commandPreapprovals:
            return SettingsRowCopy(category: .agent, title: SettingsL10n.Agent.commandPreapprovals,
                                   help: SettingsL10n.Agent.commandPreapprovalsHelp,
                                   synonyms: [SettingsL10n.Agent.allowedCommandExecutables])
        case .projectChecks:
            return SettingsRowCopy(category: .agent, title: SettingsL10n.ProjectChecks.title,
                                   help: SettingsL10n.ProjectChecks.help)
        case .userRules:
            return SettingsRowCopy(category: .agent, title: SettingsL10n.APIKeys.userRules,
                                   help: SettingsL10n.APIKeys.userRulesHelp)
        case .apiKeys:
            return SettingsRowCopy(category: .models, title: SettingsL10n.APIKeys.apiKeys,
                                   help: SettingsL10n.APIKeys.apiKeysHelp,
                                   synonyms: ["key"])
        case .localModelServer:
            return SettingsRowCopy(category: .models, title: SettingsL10n.APIKeys.localLLM,
                                   help: SettingsL10n.APIKeys.localLLMHelp)
        case .showMinimap:
            return Self.editorFeatureCopy(.minimap)
        case .showRunConfigurations:
            return Self.editorFeatureCopy(.runConfigurations)
        case .fileCaptionModel:
            return SettingsRowCopy(
                category: .editor,
                section: SettingsRegistry.fileTreeCaptions.section,
                title: String(localized: "Fill gaps with a model"),
                help: String(localized: "Off until you turn it on. When you open a trusted project, file names, paths, and short excerpts go to the chosen model. Local models stay on this Mac.")
            )
        case .liveRuleDiagnostics:
            return SettingsRowCopy(
                category: .editor,
                section: String(localized: "Rule engine"),
                title: String(localized: "Live rule diagnostics"),
                help: String(localized: "Run workspace rule packs as inline diagnostics and quick fixes.")
            )
        case .keepRecoveryCopies:
            return SettingsRowCopy(category: .editor, section: SettingsL10n.EditorSettings.recoveryCopies,
                                   title: SettingsL10n.EditorSettings.keepRecoveryCopies)
        case .formatOnSave:
            return SettingsRowCopy(category: .editor, section: SettingsL10n.Formatter.formatOnSave,
                                   title: SettingsL10n.Formatter.formatFilesOnSave,
                                   help: SettingsL10n.Formatter.formatFilesOnSaveHelp)
        case .autoCloseBrackets:
            return SettingsRowCopy(category: .editor, section: SettingsL10n.Formatter.formatOnSave,
                                   title: SettingsL10n.Formatter.autoCloseBrackets,
                                   help: SettingsL10n.Formatter.autoCloseBracketsHelp)
        case .trimTrailingWhitespace:
            return SettingsRowCopy(category: .editor, section: SettingsL10n.Formatter.formatOnSave,
                                   title: SettingsL10n.Formatter.trimWhitespace,
                                   help: SettingsL10n.Formatter.trimWhitespaceHelp)
        case .indentation:
            return SettingsRowCopy(
                category: .editor,
                section: SettingsL10n.Formatter.formatOnSave,
                title: SettingsL10n.Formatter.indentation,
                help: SettingsL10n.Formatter.indentationFallbackHelp,
                synonyms: [
                    SettingsL10n.Formatter.autoDetectIndentation,
                    SettingsL10n.Formatter.insertSpaces,
                    SettingsL10n.Formatter.tabSize
                ]
            )
        case .languageFormatters:
            return SettingsRowCopy(category: .editor, section: SettingsL10n.Formatter.formatOnSave,
                                   title: SettingsL10n.Formatter.languageFormatters,
                                   help: SettingsL10n.Formatter.languageFormattersWarning)
        case .statusLineDetail:
            return SettingsRowCopy(category: .appearance, title: L10n.StatusLineDetail.label,
                                   help: L10n.StatusLineDetail.help)
        case .fileTreePosition:
            return SettingsRowCopy(category: .appearance, section: SettingsL10n.AppearanceSettings.panelLayout,
                                   title: SettingsL10n.AppearanceSettings.fileTreePosition)
        case .aiPanelPosition:
            return SettingsRowCopy(category: .appearance, section: SettingsL10n.AppearanceSettings.panelLayout,
                                   title: SettingsL10n.AppearanceSettings.aiPanelPosition)
        case .customThemes:
            return SettingsRowCopy(category: .appearance, title: SettingsL10n.AppearanceSettings.customThemes,
                                   help: SettingsL10n.AppearanceSettings.customThemesHelp)
        case .editorFontSize:
            return SettingsRowCopy(category: .appearance, section: SettingsL10n.AppearanceSettings.font,
                                   title: String(localized: "Editor size"))
        case .reduceMotion:
            return SettingsRowCopy(
                category: .accessibility,
                section: String(localized: "Interaction"),
                title: String(localized: "Reduce motion"),
                help: String(localized: "Disable transcript animations and inline debug value popups.")
            )
        case .screenReaderAgentOutput:
            return SettingsRowCopy(
                category: .accessibility,
                section: String(localized: "Interaction"),
                title: String(localized: "Screen-reader agent output"),
                help: String(localized: "Render assistant responses without decorative transcript chrome."),
                synonyms: ["VoiceOver"]
            )
        case .singleHandInput:
            return SettingsRowCopy(
                category: .accessibility,
                section: String(localized: "Interaction"),
                title: String(localized: "Single-hand input mode"),
                help: String(localized: "Use larger review controls and apply a function-key shortcut profile.")
            )
        case .fontScaling:
            return SettingsRowCopy(
                category: .accessibility,
                title: String(localized: "Font scaling"),
                synonyms: [
                    String(localized: "UI chrome"),
                    String(localized: "Agent transcript"),
                    String(localized: "Reset font scaling")
                ]
            )
        case .assistiveCommands:
            return SettingsRowCopy(category: .accessibility, title: String(localized: "Assistive commands"),
                                   synonyms: ["Voice Control"])
        case .mcpServers:
            return SettingsRowCopy(
                category: .tools,
                title: SettingsL10n.MCP.mcpServers,
                help: SettingsL10n.MCP.mcpServersHelp,
                synonyms: [
                    SettingsL10n.MCP.cloudIntegrations,
                    SettingsL10n.MCP.customServers,
                    SettingsL10n.MCP.mcpCatalog,
                    SettingsL10n.MCP.oauthRedirectURIs,
                    SettingsL10n.MCP.connectorHealth
                ]
            )
        case .harnSkills:
            return SettingsRowCopy(category: .tools, title: SettingsL10n.Skills.harnSkills)
        case .permissionRules:
            return SettingsRowCopy(category: .permissions, title: L10n.Permissions.headline,
                                   help: L10n.Permissions.description)
        case .activityHistory:
            return SettingsRowCopy(
                category: .permissions,
                title: String(localized: "Activity"),
                help: String(localized: "What was proposed, who decided, what was shared, and what happened outside Burin.")
            )
        case .skillTrust:
            return SettingsRowCopy(category: .skillTrust, title: SettingsL10n.SkillTrust.title,
                                   help: SettingsL10n.SkillTrust.help)
        case .learnedPreferences:
            return SettingsRowCopy(category: .userProfile, title: SettingsL10n.UserProfile.sectionTitle,
                                   help: SettingsL10n.UserProfile.help)
        case .keyboardShortcuts:
            return SettingsRowCopy(category: .keyboard, title: L10n.Settings.keyboardShortcuts,
                                   synonyms: KeybindingAction.allCases.map(\.displayName))
        case .developmentEnvironment:
            return SettingsRowCopy(category: .environment, title: SettingsL10n.Environment.developmentEnvironment,
                                   help: SettingsL10n.Environment.environmentHelp)
        case .notifyTurnComplete:
            return SettingsRowCopy(category: .notifications, section: SettingsL10n.Notifications.eventsHeader,
                                   title: SettingsL10n.Notifications.turnComplete,
                                   help: SettingsL10n.Notifications.turnCompleteHelp)
        case .notifyNeedsInput:
            return SettingsRowCopy(category: .notifications, section: SettingsL10n.Notifications.eventsHeader,
                                   title: SettingsL10n.Notifications.needsInput,
                                   help: SettingsL10n.Notifications.needsInputHelp)
        case .notifyFailed:
            return SettingsRowCopy(category: .notifications, section: SettingsL10n.Notifications.eventsHeader,
                                   title: SettingsL10n.Notifications.failed,
                                   help: SettingsL10n.Notifications.failedHelp)
        case .notifyDesktop:
            return SettingsRowCopy(category: .notifications, section: SettingsL10n.Notifications.channelsHeader,
                                   title: SettingsL10n.Notifications.desktop,
                                   help: SettingsL10n.Notifications.desktopHelp)
        case .notifySound:
            return SettingsRowCopy(category: .notifications, section: SettingsL10n.Notifications.channelsHeader,
                                   title: SettingsL10n.Notifications.sound,
                                   help: SettingsL10n.Notifications.soundHelp)
        case .modelRequestDestinations:
            return SettingsRowCopy(category: .privacy, title: SettingsL10n.Privacy.inferenceSectionTitle,
                                   help: SettingsL10n.Privacy.inferenceHelp)
        case .debugMode:
            return SettingsRowCopy(category: .advanced, section: SettingsL10n.Costs.developer,
                                   title: SettingsL10n.Costs.debugMode, help: SettingsL10n.Costs.debugModeHelp)
        case .dispatcherMode:
            return SettingsRowCopy(category: .advanced, section: SettingsL10n.Costs.developer,
                                   title: SettingsL10n.Costs.dispatcherMode, help: SettingsL10n.Costs.dispatcherModeHelp)
        case .agentTestbench:
            return SettingsRowCopy(category: .advanced, section: SettingsL10n.Costs.developer,
                                   title: SettingsL10n.Costs.agentTestbench, help: SettingsL10n.Costs.agentTestbenchHelp)
        case .showPersonas:
            return SettingsRowCopy(category: .advanced, section: SettingsL10n.Costs.developer,
                                   title: SettingsL10n.Costs.showPersonas, help: SettingsL10n.Costs.showPersonasHelp)
        case .runtimeEnvironment:
            return SettingsRowCopy(category: .advanced, title: SettingsL10n.Costs.runtimeEnvironment,
                                   help: SettingsL10n.Costs.runtimeEnvironmentHelp)
        case .showCostInChat:
            return SettingsRowCopy(category: .advanced, section: SettingsL10n.Costs.usageAndCosts,
                                   title: SettingsL10n.Costs.showCostInChat, help: SettingsL10n.Costs.showCostInChatHelp)
        case .showUsageInComposer:
            return SettingsRowCopy(category: .advanced, section: SettingsL10n.Costs.usageAndCosts,
                                   title: SettingsL10n.Costs.showUsageInComposer,
                                   help: SettingsL10n.Costs.showUsageInComposerHelp)
        case .endOfTurnSummary:
            return SettingsRowCopy(
                category: .advanced,
                section: SettingsL10n.Costs.usageAndCosts,
                title: String(localized: "Show end-of-turn summary"),
                help: String(localized: "After each agent turn, show a short card with where things stand, what was done, and what comes next."),
                synonyms: [String(localized: "sitrep")]
            )
        case .about:
            return SettingsRowCopy(category: .advanced, title: SettingsL10n.MCP.about,
                                   synonyms: [SettingsL10n.MCP.version])
        }
    }
}
