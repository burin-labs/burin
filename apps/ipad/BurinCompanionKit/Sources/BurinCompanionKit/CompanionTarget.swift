import Foundation

/// A native draft becomes a canonical session after its first admitted turn.
/// Draft identities rotate when the native conversation is cleared.
public struct CompanionTarget: Codable, Sendable, Equatable, Hashable {
    public enum Conversation: Codable, Sendable, Equatable, Hashable {
        case draft(UUID)
        case session(String)
    }

    public var projectID: String
    public var conversation: Conversation

    public init(projectID: String, conversation: Conversation) {
        self.projectID = projectID
        self.conversation = conversation
    }
}

public struct CompanionControl: Codable, Sendable, Equatable {
    public enum Action: Codable, Sendable, Equatable {
        case stop
        case steer(String)
        case answer(questionID: String, text: String)
        case answerChoices(questionID: String, optionIndices: [Int])
    }
    public var id: UUID
    public var target: CompanionTarget
    public var action: Action
    /// Identifies the execution observed when Stop was requested. A replay
    /// cannot cancel a later turn in the same conversation.
    public var executionID: UUID?

    public init(target: CompanionTarget, action: Action, id: UUID = UUID(), executionID: UUID? = nil) {
        self.id = id
        self.target = target
        self.action = action
        self.executionID = executionID
    }
}

public struct CompanionStopReceipt: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable { case requested, superseded, unavailable }
    public var controlID: UUID
    public var target: CompanionTarget
    public var status: Status
    public init(controlID: UUID, target: CompanionTarget, status: Status) {
        self.controlID = controlID; self.target = target; self.status = status
    }
}

public struct CompanionSessionSummary: Codable, Sendable, Equatable, Identifiable {
    public var id: CompanionTarget { target }
    public var target: CompanionTarget
    public var title: String
    public var isRunning: Bool
    public init(target: CompanionTarget, title: String, isRunning: Bool) {
        self.target = target
        self.title = title
        self.isRunning = isRunning
    }
}

public struct CompanionSessionList: Codable, Sendable, Equatable {
    public var sessions: [CompanionSessionSummary]
    public var selected: CompanionTarget?
    public init(sessions: [CompanionSessionSummary], selected: CompanionTarget?) {
        self.sessions = sessions
        self.selected = selected
    }
}
