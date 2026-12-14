//
//  ProjectCheck.swift
//  BurinCore
//
//  One row of "How Burin checks this project", as `knowledge/memory`
//  (`action: checks`) publishes it. Harn owns the resolution and the
//  provenance wording; hosts render these fields and send edits back.
//

import Foundation

public enum ProjectCheckIntent: String, Codable, CaseIterable, Sendable {
    case test, build, lint, verify
}

public struct ProjectCheckRow: Decodable, Equatable, Identifiable, Sendable {
    public enum State: String, Decodable, Sendable {
        case resolved, unknown
    }

    public let intent: ProjectCheckIntent
    public let state: State
    /// Empty when no command is known.
    public let command: String
    /// Project-relative execution folder; empty means the project root.
    public let cwd: String
    /// Where the command came from, or what Burin does without one.
    public let originText: String
    /// The user set this command, so it can be cleared.
    public let userSet: Bool
    /// The command must pass before Burin finishes.
    public let gate: Bool

    public var id: ProjectCheckIntent { intent }

    private enum CodingKeys: String, CodingKey {
        case intent, state, command, cwd, gate
        case originText = "origin_text", userSet = "user_set"
    }

    public init(
        intent: ProjectCheckIntent,
        state: State,
        command: String,
        cwd: String = "",
        originText: String,
        userSet: Bool = false,
        gate: Bool = false
    ) {
        self.intent = intent
        self.state = state
        self.command = command
        self.cwd = cwd
        self.originText = originText
        self.userSet = userSet
        self.gate = gate
    }
}

/// An edit retains the entire execution context when created from a row.
public struct ProjectCheckEdit: Equatable, Sendable {
    public let intent: ProjectCheckIntent
    public var command: String
    public var cwd: String
    public let gate: Bool

    public init(intent: ProjectCheckIntent, command: String, cwd: String = "", gate: Bool = false) {
        self.intent = intent
        self.command = command
        self.cwd = cwd
        self.gate = gate
    }

    public init(row: ProjectCheckRow) {
        self.init(intent: row.intent, command: row.command, cwd: row.cwd, gate: row.gate)
    }

    var memoryRequest: [String: HarnValue] {
        [
            "verb": .string("set"),
            "intent": .string(intent.rawValue),
            "command": .string(command),
            "cwd": .string(cwd),
            "gate": .bool(gate)
        ]
    }
}
