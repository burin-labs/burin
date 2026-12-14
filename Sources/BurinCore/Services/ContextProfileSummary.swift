//
//  ContextProfileSummary.swift
//  BurinCore
//
//  Decoded view of the `workspace/context-profile --json` surface (issue
//  #1512). The Harn resolver maps project signals onto declarative
//  profiles (skills, tool groups, MCP presets, prompt fragments) and
//  reports redacted provenance plus a token delta versus the always-on
//  catalog. The same `context_profile_summary` shape feeds the Rust TUI
//  `/context-profile` command and the macOS IDE inspector, so the
//  provenance the user sees never drifts between surfaces.
//
//  This is a pure decode boundary — no UI dependencies — so it stays in
//  BurinCore and is unit-tested against the pipeline's real JSON shape.
//

import Foundation

/// One activated (or override-suppressed) project context profile and why
/// it matched.
public struct ContextProfileEntry: Codable, Equatable, Sendable {
    public let id: String
    /// Redacted, human-readable provenance, e.g. `"language=rust"` or
    /// ``"github remote `owner/repo`"``.
    public let reason: String
    public let skills: [String]
    public let toolGroups: [String]
    public let mcpPresets: [String]
    /// True when a user override switched this profile off; it still shows
    /// in the inspector so the user can see what is available but disabled.
    public let disabled: Bool

    public init(
        id: String,
        reason: String,
        skills: [String],
        toolGroups: [String],
        mcpPresets: [String],
        disabled: Bool
    ) {
        self.id = id
        self.reason = reason
        self.skills = skills
        self.toolGroups = toolGroups
        self.mcpPresets = mcpPresets
        self.disabled = disabled
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case id, reason, skills, disabled, toolGroups, mcpPresets
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        reason = try container.decodeIfPresent(String.self, forKey: .reason) ?? ""
        skills = try container.decodeIfPresent([String].self, forKey: .skills) ?? []
        toolGroups = try container.decodeIfPresent([String].self, forKey: .toolGroups) ?? []
        mcpPresets = try container.decodeIfPresent([String].self, forKey: .mcpPresets) ?? []
        disabled = try container.decodeIfPresent(Bool.self, forKey: .disabled) ?? false
    }
}

/// Prompt-token cost of the activated profiles versus the always-on
/// catalog they replace. The saving is what keeps value-tier models cheap
/// on projects that do not need the guidance.
public struct ContextProfileTokenDelta: Codable, Equatable, Sendable {
    public let activatedTokens: Int
    public let alwaysOnTokens: Int
    public let savedTokens: Int

    public init(activatedTokens: Int, alwaysOnTokens: Int, savedTokens: Int) {
        self.activatedTokens = activatedTokens
        self.alwaysOnTokens = alwaysOnTokens
        self.savedTokens = savedTokens
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case activatedTokens, alwaysOnTokens, savedTokens }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        activatedTokens = try container.decodeIfPresent(Int.self, forKey: .activatedTokens) ?? 0
        alwaysOnTokens = try container.decodeIfPresent(Int.self, forKey: .alwaysOnTokens) ?? 0
        savedTokens = try container.decodeIfPresent(Int.self, forKey: .savedTokens) ?? 0
    }
}

/// Curated provenance for the active project context profiles.
public struct ContextProfileSummary: Codable, Equatable, Sendable {
    /// False when the user turned auto context profiles off for this
    /// project; activation is suppressed and the always-on catalog stands.
    public let enabled: Bool
    public let profileIds: [String]
    public let profiles: [ContextProfileEntry]
    public let tokenDelta: ContextProfileTokenDelta?

    public init(
        enabled: Bool,
        profileIds: [String],
        profiles: [ContextProfileEntry],
        tokenDelta: ContextProfileTokenDelta?
    ) {
        self.enabled = enabled
        self.profileIds = profileIds
        self.profiles = profiles
        self.tokenDelta = tokenDelta
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case enabled, profiles, profileIds, tokenDelta }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        profileIds = try container.decodeIfPresent([String].self, forKey: .profileIds) ?? []
        profiles = try container.decodeIfPresent([ContextProfileEntry].self, forKey: .profiles) ?? []
        tokenDelta = try container.decodeIfPresent(ContextProfileTokenDelta.self, forKey: .tokenDelta)
    }

    /// True when no profile matched — a bare folder that activates nothing
    /// and adds zero profile prompt tokens.
    public var isMinimalActivation: Bool { enabled && profiles.isEmpty }

    /// Decode the JSON emitted by `workspace/context-profile --json`.
    public static func decode(from json: String) throws -> ContextProfileSummary {
        guard let data = json.data(using: .utf8) else {
            throw ContextProfileSummaryError.invalidEncoding
        }
        return try JSONDecoder().decode(ContextProfileSummary.self, from: data)
    }
}

public enum ContextProfileSummaryError: Error, Equatable {
    case invalidEncoding
}
