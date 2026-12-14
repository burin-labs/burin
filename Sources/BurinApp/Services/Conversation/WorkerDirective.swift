//
//  WorkerDirective.swift
//  burin
//
//  User-issued lifecycle directives (cancel / continue / retask) for delegated
//  workers. Persisted per-worker so the IDE can show an authoritative history
//  of instructions and results across sessions.
//

import Foundation

enum WorkerDirectiveKind: String, Codable, CaseIterable, Equatable {
    case cancel
    case `continue`
    case retask

    var label: String {
        switch self {
        case .cancel: return String(localized: "Cancel")
        case .continue: return String(localized: "Continue")
        case .retask: return String(localized: "Retask")
        }
    }

    var iconName: String {
        switch self {
        case .cancel: return "stop.circle.fill"
        case .continue: return "arrow.uturn.right.circle.fill"
        case .retask: return "rectangle.split.3x1"
        }
    }
}

struct WorkerDirective: Identifiable, Codable, Equatable {
    let id: UUID
    let workerId: String
    let kind: WorkerDirectiveKind
    let instruction: String?
    let issuedAt: Date

    init(
        id: UUID = UUID(),
        workerId: String,
        kind: WorkerDirectiveKind,
        instruction: String? = nil,
        issuedAt: Date = Date()
    ) {
        self.id = id
        self.workerId = workerId
        self.kind = kind
        self.instruction = instruction?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.issuedAt = issuedAt
    }
}

/// Cross-pane payload describing a user-issued worker control action. Posted
/// as the `userInfo` of `.workerControlIntent` notifications so that any
/// observer (notably `ConversationManager`) can materialize the intent into
/// an agent send without holding a direct reference to the sidebar.
struct WorkerControlIntent {
    let workerId: String
    let workerName: String
    let originalTask: String
    let summary: String
    let kind: WorkerDirectiveKind
    let instruction: String?

    static let payloadKey = "burin.workerControlIntent"

    var asUserInfo: [AnyHashable: Any] {
        [Self.payloadKey: self]
    }

    static func from(userInfo: [AnyHashable: Any]?) -> WorkerControlIntent? {
        userInfo?[payloadKey] as? WorkerControlIntent
    }
}

extension Notification.Name {
    static let workerControlIntent = Notification.Name("burin.workerControlIntent")
}
