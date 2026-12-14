//
//  RestoreMode.swift
//  BurinCore
//
//  Shared restore-mode vocabulary for surfaces that orchestrate Harn's
//  `session/restore_tool_call` and `session/truncate` ACP primitives.
//

public enum RestoreMode: String, CaseIterable, Sendable, Equatable, Hashable {
    case files
    case convo
    case both

    public var restoresFiles: Bool {
        self == .files || self == .both
    }

    public var truncatesConversation: Bool {
        self == .convo || self == .both
    }

    public var displayName: String {
        switch self {
        case .files: return "Files only"
        case .convo: return "Conversation only"
        case .both: return "Files and conversation"
        }
    }

    public var explanation: String {
        switch self {
        case .files: return "Revert file changes captured for this tool call."
        case .convo: return "Remove transcript messages after this point; leave files unchanged."
        case .both: return "Revert captured file changes and remove later transcript messages."
        }
    }
}
