//
//  SettingsRegistry.swift
//  BurinCore
//
//  Declarative settings schema shared by Burin surfaces.
//

import Foundation

public enum SettingCategory: String, CaseIterable, Codable, Sendable {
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

    public func breadcrumb(section: String) -> String {
        if section.isEmpty || section == displayName { return displayName }
        return "\(displayName) › \(section)"
    }

    /// Stable English breadcrumb label for search results.
    public var displayName: String {
        switch self {
        case .agent: return "Agent"
        case .models: return "Models & Keys"
        case .editor: return "Editor"
        case .appearance: return "Appearance"
        case .accessibility: return "Accessibility"
        case .tools: return "Tools"
        case .permissions: return "Permissions"
        case .skillTrust: return "Skill Trust"
        case .userProfile: return "User Profile"
        case .keyboard: return "Keyboard"
        case .environment: return "Environment"
        case .notifications: return "Notifications"
        case .privacy: return "Privacy"
        case .telemetry: return "Telemetry"
        case .advanced: return "Advanced"
        }
    }
}

public enum SettingValueType: String, Codable, Sendable {
    case bool
    case string
    case integer
    case double
}

public enum SettingDefaultValue: Codable, Equatable, Sendable {
    case bool(Bool)
    case string(String)
    case integer(Int)
    case double(Double)

    public var valueType: SettingValueType {
        switch self {
        case .bool: return .bool
        case .string: return .string
        case .integer: return .integer
        case .double: return .double
        }
    }
}

public struct SettingDescriptor: Codable, Equatable, Sendable {
    public let key: String
    public let category: SettingCategory
    /// Owning section within the category (breadcrumb middle segment).
    public let section: String
    public let title: String
    public let help: String
    public let keywords: [String]
    /// Extra aliases / synonyms that should participate in matching.
    public let synonyms: [String]
    /// Option / value labels (e.g. Dark, Light) that should participate in matching.
    public let valueLabels: [String]
    public let valueType: SettingValueType
    public let defaultValue: SettingDefaultValue

    /// Stable deep-link / scroll-anchor identity. Equals `key` for registry rows.
    public var rowID: String { key }

    public var breadcrumb: String {
        category.breadcrumb(section: section)
    }

    public init(
        key: String,
        category: SettingCategory,
        section: String? = nil,
        title: String,
        help: String = "",
        keywords: [String] = [],
        synonyms: [String] = [],
        valueLabels: [String] = [],
        valueType: SettingValueType,
        defaultValue: SettingDefaultValue
    ) {
        self.key = key
        self.category = category
        self.section = section ?? category.displayName
        self.title = title
        self.help = help
        self.keywords = keywords
        self.synonyms = synonyms
        self.valueLabels = valueLabels
        self.valueType = valueType
        self.defaultValue = defaultValue
    }

    /// Returns a copy with host-localized searchable strings merged in.
    /// Does not send any data off-device; callers supply already-localized text.
    public func enrichingSearchText(
        title localizedTitle: String? = nil,
        section localizedSection: String? = nil,
        help localizedHelp: String? = nil,
        synonyms extraSynonyms: [String] = [],
        valueLabels extraValueLabels: [String] = []
    ) -> SettingDescriptor {
        SettingDescriptor(
            key: key,
            category: category,
            section: localizedSection ?? section,
            title: localizedTitle ?? title,
            help: localizedHelp ?? help,
            keywords: keywords,
            synonyms: Array(Set(synonyms + extraSynonyms)),
            valueLabels: Array(Set(valueLabels + extraValueLabels)),
            valueType: valueType,
            defaultValue: defaultValue
        )
    }

    private enum CodingKeys: String, CodingKey {
        case key
        case category
        case section
        case title
        case help
        case keywords
        case synonyms
        case valueLabels
        case valueType
        case defaultValue
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(String.self, forKey: .key)
        category = try container.decode(SettingCategory.self, forKey: .category)
        title = try container.decode(String.self, forKey: .title)
        help = try container.decodeIfPresent(String.self, forKey: .help) ?? ""
        keywords = try container.decodeIfPresent([String].self, forKey: .keywords) ?? []
        synonyms = try container.decodeIfPresent([String].self, forKey: .synonyms) ?? []
        valueLabels = try container.decodeIfPresent([String].self, forKey: .valueLabels) ?? []
        valueType = try container.decode(SettingValueType.self, forKey: .valueType)
        defaultValue = try container.decode(SettingDefaultValue.self, forKey: .defaultValue)
        section = try container.decodeIfPresent(String.self, forKey: .section) ?? category.displayName
    }
}

public enum SettingsRegistry {
    public static let agentModeEnabled = SettingDescriptor(
        key: "burin_agentModeEnabled",
        category: .agent,
        title: "Agent-first mode",
        help: "Full-screen chat interface. Files display as artifacts in the conversation stream.",
        keywords: ["agent first", "agent-first", "fullscreen chat"],
        synonyms: ["agent follow", "follow agent", "agent mode"],
        valueType: .bool,
        defaultValue: .bool(false)
    )

    public static let enableWebTools = SettingDescriptor(
        key: "burin_enableWebTools",
        category: .agent,
        title: "Enable web tools",
        help: "Allow the agent to search the web and fetch URLs.",
        keywords: ["web search", "fetch", "internet"],
        valueType: .bool,
        defaultValue: .bool(true)
    )

    public static let defaultWorkspaceMountMode = SettingDescriptor(
        key: "burin_defaultWorkspaceMountMode",
        category: .agent,
        title: "Access for added folders",
        help: "Preselected when you add another folder to this workspace. You can change it for each folder. Approval mode sets which actions need your OK.",
        keywords: ["mount", "permissions", "mount permissions", "workspace mount"],
        synonyms: ["mount mode", "default mount", "file access", "default file access"],
        valueLabels: ["Read Only", "Extend", "Sandboxed", "read only", "permissions"],
        valueType: .string,
        defaultValue: .string("read_only")
    )

    public static let ambientAdvisor = SettingDescriptor(
        key: "burin_ambientAdvisorEnabled",
        category: .agent,
        title: "Ambient advisor",
        help: "Shows at most one confidence-gated tip from grounded editor and project-context signals.",
        keywords: ["advisor", "tips", "ambient"],
        valueType: .bool,
        defaultValue: .bool(false)
    )

    public static let colorScheme = SettingDescriptor(
        key: "burin_colorScheme",
        category: .appearance,
        section: "Appearance",
        title: "Appearance mode",
        help: "Choose System, Light, or Dark color scheme.",
        keywords: ["color scheme", "appearance mode", "theme mode"],
        synonyms: ["theme", "appearance", "color mode", "ui theme"],
        valueLabels: ["System", "Light", "Dark"],
        valueType: .string,
        defaultValue: .string("system")
    )

    public static let themePack = SettingDescriptor(
        key: "burin_themePack",
        category: .appearance,
        section: "Appearance",
        title: "Color theme",
        help: "Color theme pack for editor and chrome.",
        keywords: ["theme pack", "color theme", "palette"],
        synonyms: ["theme"],
        valueType: .string,
        defaultValue: .string("default")
    )

    public static let terminalTheme = SettingDescriptor(
        key: "burin_terminalTheme",
        category: .appearance,
        section: "Appearance",
        title: "Terminal Theme",
        help: "Whether the terminal follows the editor appearance or stays dark/light.",
        keywords: ["terminal theme", "terminal appearance"],
        synonyms: ["follow editor"],
        valueLabels: ["Follow Editor", "Always Dark", "Always Light"],
        valueType: .string,
        defaultValue: .string("followEditor")
    )

    public static let sessionTranscriptFormat = SettingDescriptor(
        key: "burin_sessionTranscriptFormat",
        category: .appearance,
        section: "Appearance",
        title: "Session transcript format",
        help: "Show agent sessions as formatted messages or raw session records.",
        keywords: ["session", "transcript", "markdown", "raw", "JSON"],
        valueLabels: ["Markdown", "Raw"],
        valueType: .string,
        defaultValue: .string("markdown")
    )

    public static let font = SettingDescriptor(
        key: "editorFontFamily",
        category: .appearance,
        section: "Font",
        title: "Font",
        help: "Editor and UI font family.",
        keywords: ["editor font", "UI font", "font family", "typeface"],
        synonyms: ["fonts", "typeface"],
        valueType: .string,
        defaultValue: .string("System Monospaced")
    )

    public static let llmModel = SettingDescriptor(
        key: "burin_llmModel",
        category: .models,
        section: "LLM Model",
        title: "LLM Model",
        help: "Default model and provider used for chat and agent runs.",
        keywords: ["model", "llm", "provider", "catalog"],
        synonyms: ["models", "model picker", "model provider"],
        valueType: .string,
        defaultValue: .string("")
    )

    public static let historyRetentionDays = SettingDescriptor(
        key: "tui.history.retentionDays",
        category: .privacy,
        section: "Local history",
        title: "Keep local project history",
        help: "When a project opens, remove chats not used for this long and tool output written before then.",
        keywords: ["history", "retention", "privacy", "delete", "forget", "sessions"],
        synonyms: ["clear history", "data retention", "forget project"],
        valueType: .integer,
        defaultValue: .integer(30)
    )

    public static let otelEnabled = SettingDescriptor(
        key: BurinOTelSettings.enabledDefaultsKey,
        category: .telemetry,
        section: "Telemetry",
        title: "Enable OpenTelemetry export",
        valueType: .bool,
        defaultValue: .bool(false)
    )

    public static let otelEndpoint = SettingDescriptor(
        key: BurinOTelSettings.endpointDefaultsKey,
        category: .telemetry,
        section: "Telemetry",
        title: "OpenTelemetry endpoint",
        valueType: .string,
        defaultValue: .string("")
    )

    public static let otelServiceName = SettingDescriptor(
        key: BurinOTelSettings.serviceNameDefaultsKey,
        category: .telemetry,
        section: "Telemetry",
        title: "OpenTelemetry service name",
        valueType: .string,
        defaultValue: .string(BurinOTelSettings.defaultServiceName)
    )

    public static let crashReporting = SettingDescriptor(
        key: CrashConsent.userDefaultsKey,
        category: .telemetry,
        section: "Telemetry",
        title: "Crash & error reporting",
        help: "Saves uncaught exceptions and agent pipeline failures as JSON files on this Mac for later review or sharing in bug reports. Nothing is sent anywhere. Off by default.",
        keywords: ["crash", "error", "reporting", "diagnostics", "bug reports", "crash reports"],
        synonyms: ["crash reporting", "error reporting"],
        valueType: .bool,
        defaultValue: .bool(false)
    )

    public static let ollamaNumCtx = SettingDescriptor(
        key: OllamaRuntimeSettings.numCtxDefaultsKey,
        category: .models,
        section: "Ollama",
        title: "Ollama context window",
        valueType: .integer,
        defaultValue: .integer(OllamaRuntimeSettings.defaultNumCtx)
    )

    public static let ollamaKeepAlive = SettingDescriptor(
        key: OllamaRuntimeSettings.keepAliveDefaultsKey,
        category: .models,
        section: "Ollama",
        title: "Ollama keep-alive",
        valueType: .string,
        defaultValue: .string(OllamaRuntimeSettings.defaultKeepAlive)
    )

    // Notifications are persisted in the shared `~/.burin/config.json`
    // `notifications` block, not UserDefaults. These descriptors exist for
    // settings search / category discovery; binding goes through
    // `NotificationSettings`, so the `key`s are stable identifiers only.
    public static let notificationsEnabled = SettingDescriptor(
        key: "notifications.enabled",
        category: .notifications,
        section: "Notifications",
        title: "Enable notifications",
        keywords: ["notification", "notify", "alert", "turn complete", "needs input", "desktop", "sound"],
        valueType: .bool,
        defaultValue: .bool(false)
    )

    public static let notificationsOnlyWhenUnfocused = SettingDescriptor(
        key: "notifications.onlyWhenUnfocused",
        category: .notifications,
        section: "Notifications",
        title: "Only notify when Burin is in the background",
        keywords: ["notification", "focus", "background", "unfocused"],
        valueType: .bool,
        defaultValue: .bool(true)
    )

    // Session names are persisted in the shared `~/.burin/config.json`
    // `sessionTitles` block, the same one the TUI reads, so a choice made in
    // either surface is honored by both. Binding goes through
    // `SessionTitleSettings`; the `key` is a stable identifier only.
    public static let sessionNames = SettingDescriptor(
        key: "sessionTitles.mode",
        category: .agent,
        section: "Session",
        title: "Session names",
        help: "Choose who names your sessions. \"Name sessions from the work\" picks a short name once a session gets going and keeps names different from each other. \"Name sessions on this device\" keeps names on your Mac. \"Use my first line\" generates nothing.",
        keywords: ["session name", "title", "rename", "tab", "conversation name", "chat name"],
        synonyms: ["auto title", "auto-title", "name sessions", "session title"],
        valueLabels: [
            "Name sessions from the work",
            "Name sessions on this device",
            "Use my first line"
        ],
        valueType: .string,
        defaultValue: .string("smart")
    )

    public static let fileTreeCaptions = SettingDescriptor(
        key: "fileBlurbs.enabled",
        category: .editor,
        section: "File tree captions",
        title: "File tree captions",
        help: "Show repository descriptions and fill missing captions with a model within a daily limit.",
        keywords: ["file tree", "captions", "file descriptions", "model", "daily limit"],
        synonyms: ["file blurbs", "folder descriptions", "caption model"],
        valueType: .bool,
        defaultValue: .bool(false)
    )

    public static let rewindConfirmation = SettingDescriptor(
        key: "rewind.confirmation",
        category: .agent,
        section: "Rewind",
        title: "When you rewind to a message",
        help: "Show which files a rewind restores and ask first, or rewind straight away. A rewind that would keep a file or cannot undo something still asks.",
        keywords: ["rewind", "undo", "escape", "fork", "restore files", "preview"],
        synonyms: ["don't show again", "skip rewind preview"],
        valueLabels: ["Ask first", "Rewind with files", "Conversation only"],
        valueType: .string,
        defaultValue: .string("preview")
    )

    public static let gitHubCliLogin = SettingDescriptor(
        key: "githubCliLogin.decision",
        category: .agent,
        title: "Use your GitHub login for gh commands",
        help: "Read-only gh commands, like listing issues, can then see your private repositories. Only in trusted folders. Turning it on counts from your next message. Turning it off ends it at once, also in open chats. With the sandbox off, gh uses its own login whatever you choose here.",
        keywords: ["github", "gh", "login", "sign in", "issues", "pull requests", "private repositories"],
        valueType: .bool,
        defaultValue: .bool(false)
    )

    public static let recoveryCopies = SettingDescriptor(
        key: "burin_autoSaveEnabled",
        category: .editor,
        title: "Recovery copies",
        help: "Keep unsaved changes for recovery. Save writes your original files.",
        keywords: ["auto save", "autosave", "unsaved", "crash recovery", "backup", "save trigger", "interval"],
        valueType: .bool,
        defaultValue: .bool(true)
    )

    /// Authoritative searchable rendered-control catalog.
    /// Every user-facing control that participates in Settings search must appear
    /// here exactly once; UI rows deep-link via `rowID` / `key`.
    public static let all: [SettingDescriptor] = [
        agentModeEnabled,
        sessionNames,
        fileTreeCaptions,
        rewindConfirmation,
        gitHubCliLogin,
        recoveryCopies,
        enableWebTools,
        defaultWorkspaceMountMode,
        ambientAdvisor,
        colorScheme,
        themePack,
        terminalTheme,
        sessionTranscriptFormat,
        font,
        llmModel,
        historyRetentionDays,
        otelEnabled,
        otelEndpoint,
        otelServiceName,
        crashReporting,
        ollamaNumCtx,
        ollamaKeepAlive,
        notificationsEnabled,
        notificationsOnlyWhenUnfocused
    ]

    public static let legacyUnnamespacedKeys: Set<String> = [
        "fontSizeAdjustment",
        "editorFontFamily",
        "uiFontFamily",
        "enableGhostText"
    ]

    /// Keys that address a block in the shared `~/.burin/config.json` rather
    /// than a `UserDefaults` entry.
    ///
    /// These are not legacy and must not be renamed into the `burin` namespace:
    /// the TUI reads the same file and the same paths, so the spelling is a
    /// cross-surface contract. The `burin_` prefix exists to keep this app's
    /// `UserDefaults` out of other apps' way, which is a problem shared config
    /// does not have.
    public static let sharedConfigKeys: Set<String> = [
        "notifications.enabled",
        "notifications.onlyWhenUnfocused",
        "sessionTitles.mode",
        "fileBlurbs.enabled",
        "rewind.confirmation",
        "githubCliLogin.decision",
        "tui.history.retentionDays"
    ]

    public static func descriptor(forKey key: String) -> SettingDescriptor? {
        all.first { $0.key == key }
    }

    public static func bool(
        for descriptor: SettingDescriptor,
        userDefaults: UserDefaults = .standard
    ) -> Bool {
        guard case let .bool(defaultValue) = descriptor.defaultValue else {
            preconditionFailure("SettingsRegistry.bool requires a bool descriptor")
        }
        guard userDefaults.object(forKey: descriptor.key) != nil else {
            return defaultValue
        }
        return userDefaults.bool(forKey: descriptor.key)
    }
}
