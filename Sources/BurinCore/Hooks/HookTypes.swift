//
//  HookTypes.swift
//  BurinCore
//
//  Codable settings and response types for lifecycle hooks.
//

import Foundation

public enum HookEvent: String, CaseIterable, Codable, Sendable {
    case preToolUse = "PreToolUse"
    case postToolUse = "PostToolUse"
    case userPromptSubmit = "UserPromptSubmit"
    case stop = "Stop"
    case subagentStop = "SubagentStop"
    case sessionStart = "SessionStart"
    case sessionEnd = "SessionEnd"
}

public enum HookConfigSource: String, Codable, Sendable {
    case user
    case project
}

public struct HookCommandDefinition: Codable, Hashable, Sendable {
    public let type: String
    public let command: String
    public let timeoutSeconds: Int?

    public init(
        type: String = "command",
        command: String,
        timeoutSeconds: Int? = nil
    ) {
        self.type = type
        self.command = command
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct HookMatcherDefinition: Codable, Hashable, Sendable {
    public let matcher: String?
    public let filePattern: String?
    public let hooks: [HookCommandDefinition]

    enum CodingKeys: String, CodingKey {
        case matcher
        case filePattern
        case fileGlob
        case hooks
    }

    public init(
        matcher: String? = nil,
        filePattern: String? = nil,
        hooks: [HookCommandDefinition]
    ) {
        self.matcher = matcher
        self.filePattern = filePattern
        self.hooks = hooks
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        matcher = try container.decodeIfPresent(String.self, forKey: .matcher)
        filePattern =
            try container.decodeIfPresent(String.self, forKey: .filePattern)
            ?? container.decodeIfPresent(String.self, forKey: .fileGlob)
        hooks = try container.decodeIfPresent([HookCommandDefinition].self, forKey: .hooks) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(matcher, forKey: .matcher)
        try container.encodeIfPresent(filePattern, forKey: .filePattern)
        try container.encode(hooks, forKey: .hooks)
    }
}

public struct HooksConfig: Codable, Sendable {
    public let hooks: [HookEvent: [HookMatcherDefinition]]

    public init(hooks: [HookEvent: [HookMatcherDefinition]]) {
        self.hooks = hooks
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicCodingKey.self)
        var decoded: [HookEvent: [HookMatcherDefinition]] = [:]
        for key in container.allKeys {
            guard let event = HookEvent(rawValue: key.stringValue) else {
                continue
            }
            decoded[event] = try container.decode([HookMatcherDefinition].self, forKey: key)
        }
        hooks = decoded
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: DynamicCodingKey.self)
        for (event, matchers) in hooks {
            try container.encode(matchers, forKey: DynamicCodingKey(event.rawValue))
        }
    }
}

public struct RuleEngineSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var ruleDirs: [String]
    public var rulePacks: [String]

    public init(
        enabled: Bool = true,
        ruleDirs: [String] = [],
        rulePacks: [String] = []
    ) {
        self.enabled = enabled
        self.ruleDirs = ruleDirs
        self.rulePacks = rulePacks
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case enabled, ruleDirs, rulePacks }
}

public struct BurinSettings: Codable, Sendable {
    public var hooks: HooksConfig?
    public var ruleEngine: RuleEngineSettings?

    public init(hooks: HooksConfig? = nil, ruleEngine: RuleEngineSettings? = nil) {
        self.hooks = hooks
        self.ruleEngine = ruleEngine
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case hooks, ruleEngine }
}

public struct HookDefinition: Identifiable, Hashable, Sendable {
    public let source: HookConfigSource
    public let event: HookEvent
    public let matcher: String?
    public let filePattern: String?
    public let command: HookCommandDefinition

    public var id: String {
        [
            source.rawValue,
            event.rawValue,
            matcher ?? "*",
            filePattern ?? "*",
            command.command
        ].joined(separator: "::")
    }

    public init(
        source: HookConfigSource,
        event: HookEvent,
        matcher: String?,
        filePattern: String?,
        command: HookCommandDefinition
    ) {
        self.source = source
        self.event = event
        self.matcher = matcher
        self.filePattern = filePattern
        self.command = command
    }
}

public struct HookCommandRestrictions: Codable, Hashable, Sendable {
    public let allowedTools: [String]
    public let allowedWritePaths: [String]
    public let sideEffectLevel: String?

    public init(
        allowedTools: [String] = [],
        allowedWritePaths: [String] = [],
        sideEffectLevel: String? = nil
    ) {
        self.allowedTools = allowedTools
        self.allowedWritePaths = allowedWritePaths
        self.sideEffectLevel = sideEffectLevel
    }
}

public struct HookTelemetrySnapshot: Equatable, Sendable {
    public let matchedCount: Int
    public let firedCount: Int
    public let blockedCount: Int

    public init(matchedCount: Int = 0, firedCount: Int = 0, blockedCount: Int = 0) {
        self.matchedCount = matchedCount
        self.firedCount = firedCount
        self.blockedCount = blockedCount
    }
}

public struct HookExecutionResponse: Equatable, Sendable {
    public let blockedMessage: String?
    public let reminders: [ReminderSpec]
    public let warnings: [String]
    public let telemetry: HookTelemetrySnapshot

    public init(
        blockedMessage: String? = nil,
        reminders: [ReminderSpec] = [],
        warnings: [String] = [],
        telemetry: HookTelemetrySnapshot = .init()
    ) {
        self.blockedMessage = blockedMessage
        self.reminders = reminders
        self.warnings = warnings
        self.telemetry = telemetry
    }
}

public enum HookResult: Equatable, Sendable {
    case proceed
    case reminders([ReminderSpec])
    case blocked(message: String)
}

/// Wire shape for hook commands that emit a JSON envelope on stdout. Maps to
/// the documented settings-backed hook schema: `{"reminders": [...],
/// "blockedMessage": "..."}`. `blockedMessage` is honored only when the
/// command also exits with code 2 (the canonical "blocked" signal); JSON-only
/// blocks without a non-zero exit are ignored to keep the exit-code contract
/// authoritative.
struct HookStdoutEnvelope: Codable {
    let reminders: [ReminderSpec]
    let blockedMessage: String?

    init(reminders: [ReminderSpec] = [], blockedMessage: String? = nil) {
        self.reminders = reminders
        self.blockedMessage = blockedMessage
    }

    private enum CodingKeys: String, CodingKey {
        case reminders
        case blockedMessage = "blocked_message"
        case blockedMessageCamel = "blockedMessage"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        reminders = try container.decodeIfPresent([ReminderSpec].self, forKey: .reminders) ?? []
        blockedMessage = try container.decodeIfPresent(String.self, forKey: .blockedMessage)
            ?? container.decodeIfPresent(String.self, forKey: .blockedMessageCamel)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(reminders, forKey: .reminders)
        try container.encodeIfPresent(blockedMessage, forKey: .blockedMessage)
    }
}

public struct HookExecutionRequest: @unchecked Sendable {
    public let event: HookEvent
    public let toolName: String?
    public let candidatePaths: [String]
    public let payload: [String: Any]
    public let restrictions: HookCommandRestrictions?
    /// Set when a reply asks for the hook: whether that reply still runs.
    var isWanted: (@Sendable () -> Bool)?

    public init(
        event: HookEvent,
        toolName: String? = nil,
        candidatePaths: [String] = [],
        payload: [String: Any] = [:],
        restrictions: HookCommandRestrictions? = nil
    ) {
        self.event = event
        self.toolName = toolName
        self.candidatePaths = candidatePaths
        self.payload = payload
        self.restrictions = restrictions
    }
}

private struct DynamicCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init(_ stringValue: String) {
        self.stringValue = stringValue
        intValue = nil
    }

    init?(stringValue: String) {
        self.init(stringValue)
    }

    init?(intValue: Int) {
        stringValue = "\(intValue)"
        self.intValue = intValue
    }
}
