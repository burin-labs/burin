//
//  ActiveSkill.swift
//  BurinCore
//
//  UI-facing snapshot of a skill that Harn activated for the current
//  turn. Populated from `skill_activated` / `skill_scope_tools` ACP
//  session updates, then consumed by the IDE's Tool Use chip row so
//  the user can see which SKILL.md is shaping the model's tool
//  vocabulary at any given moment.
//

import Foundation

/// Snapshot of an active Harn skill as surfaced to the IDE. Immutable
/// value type — the presenter rebuilds the array on each lifecycle
/// event rather than mutating entries in place.
public struct ActiveSkill: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let iteration: Int
    public let reason: String?
    public let allowedTools: [String]

    public init(
        name: String,
        iteration: Int,
        reason: String? = nil,
        allowedTools: [String] = []
    ) {
        self.id = name
        self.name = name
        self.iteration = iteration
        self.reason = reason
        self.allowedTools = allowedTools
    }

    public func withAllowedTools(_ allowedTools: [String]) -> ActiveSkill {
        ActiveSkill(
            name: name,
            iteration: iteration,
            reason: reason,
            allowedTools: allowedTools
        )
    }
}

public enum SkillActivationState: String, Sendable, Equatable, Hashable {
    case eligible
    case shown
    case omitted
    case loaded
}

public struct SkillStateSnapshot: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let state: SkillActivationState
    public let eligible: Bool
    public let shown: Bool
    public let omitted: Bool
    public let loaded: Bool
    public let reason: String?
    public let omissionReason: String?
    public let allowedTools: [String]
    public let iteration: Int?

    public init(
        name: String,
        state: SkillActivationState,
        eligible: Bool,
        shown: Bool,
        omitted: Bool,
        loaded: Bool,
        reason: String? = nil,
        omissionReason: String? = nil,
        allowedTools: [String] = [],
        iteration: Int? = nil
    ) {
        self.id = name
        self.name = name
        self.state = state
        self.eligible = eligible
        self.shown = shown
        self.omitted = omitted
        self.loaded = loaded
        self.reason = reason
        self.omissionReason = omissionReason
        self.allowedTools = allowedTools
        self.iteration = iteration
    }

    init?(value: ACPValue) {
        guard let object = value.objectValue else { return nil }
        let name = object["name"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else { return nil }
        let explicitState = object["state"]?.stringValue
            .flatMap(SkillActivationState.init(rawValue:))
        let explicitlyLoaded = explicitState == .loaded
        let loaded = object["loaded"]?.boolValue ?? explicitlyLoaded
        let explicitlyShown = explicitState == .shown || explicitlyLoaded
        let shown = object["shown"]?.boolValue ?? explicitlyShown
        let explicitlyOmitted = explicitState == .omitted
        let omitted = object["omitted"]?.boolValue ?? explicitlyOmitted
        let eligible = object["eligible"]?.boolValue ?? true
        let state = explicitState ?? Self.derivedState(loaded: loaded, shown: shown, omitted: omitted)
        self.init(
            name: name,
            state: state,
            eligible: eligible,
            shown: shown,
            omitted: omitted,
            loaded: loaded,
            reason: object["reason"]?.stringValue?.nonEmptyTrimmed,
            omissionReason: object["omissionReason"]?.stringValue?.nonEmptyTrimmed
                ?? object["omission_reason"]?.stringValue?.nonEmptyTrimmed,
            allowedTools: Self.stringList(object["allowedTools"] ?? object["allowed_tools"]),
            iteration: object["iteration"]?.intValue
        )
    }

    public func withLoaded(iteration: Int?, reason: String?, allowedTools: [String]) -> SkillStateSnapshot {
        SkillStateSnapshot(
            name: name,
            state: .loaded,
            eligible: true,
            shown: shown,
            omitted: omitted,
            loaded: true,
            reason: self.reason ?? reason,
            omissionReason: omissionReason,
            allowedTools: allowedTools.isEmpty ? self.allowedTools : allowedTools,
            iteration: iteration ?? self.iteration
        )
    }

    private static func derivedState(
        loaded: Bool,
        shown: Bool,
        omitted: Bool
    ) -> SkillActivationState {
        if loaded { return .loaded }
        if shown { return .shown }
        if omitted { return .omitted }
        return .eligible
    }

    private static func stringList(_ value: ACPValue?) -> [String] {
        (value?.arrayValue ?? []).compactMap { item in
            item.stringValue?.nonEmptyTrimmed
        }
    }
}

private extension String {
    var nonEmptyTrimmed: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Most recent tool-search event surfaced from Harn. `promoted` is the
/// list of tool names that the BM25 / native search path just loaded
/// into the turn's contract prompt — useful for a "Tool search:
/// promoted X, Y, Z" hint in the chip row.
public struct ToolSearchSnapshot: Equatable, Hashable, Sendable {
    public let query: String
    public let promoted: [String]
    public let strategy: String?
    public let mode: String?
    public let timestamp: Date

    public init(
        query: String,
        promoted: [String],
        strategy: String?,
        mode: String?,
        timestamp: Date = Date()
    ) {
        self.query = query
        self.promoted = promoted
        self.strategy = strategy
        self.mode = mode
        self.timestamp = timestamp
    }
}
