import Foundation

public struct CompanionGalleryQuery: Codable, Sendable, Equatable {
    public var id: UUID
    public var projectID: String
    public var text: String
    public init(projectID: String, text: String, id: UUID = UUID()) { self.id = id; self.projectID = projectID; self.text = text }
}

/// Provider-qualified source identity; the source retains task truth.
public struct CompanionWorkItem: Codable, Sendable, Equatable, Identifiable {
    public enum State: String, Codable, Sendable { case available, inFlight, needsDecision, continuation, unknown }
    public var id: String
    public var projectID: String
    public var title: String
    public var provider: String
    public var externalID: String
    public var sourceURL: String?
    public var observedAt: Date
    public var state: State
    public var target: CompanionTarget?
    public var matchReason: String
    public var notebookID: UUID?
    public init(id: String, projectID: String, title: String, provider: String, externalID: String, sourceURL: String?, observedAt: Date, state: State, target: CompanionTarget?, matchReason: String, notebookID: UUID? = nil) {
        self.id = id; self.projectID = projectID; self.title = title; self.provider = provider; self.externalID = externalID
        self.sourceURL = sourceURL; self.observedAt = observedAt; self.state = state; self.target = target; self.matchReason = matchReason
        self.notebookID = notebookID
    }
}

public struct CompanionGallery: Codable, Sendable, Equatable {
    public var requestID: UUID
    public var projectID: String
    public var items: [CompanionWorkItem]
    public var incomplete: Bool
    public var error: String?
    public init(requestID: UUID, projectID: String, items: [CompanionWorkItem], incomplete: Bool, error: String? = nil) {
        self.requestID = requestID; self.projectID = projectID; self.items = items; self.incomplete = incomplete; self.error = error
    }
}

public struct CompanionOpenWorkItem: Codable, Sendable, Equatable {
    public var id: UUID
    public var projectID: String
    public var itemID: String?
    public var notebookID: UUID
    public init(projectID: String, itemID: String? = nil, notebookID: UUID, id: UUID = UUID()) {
        self.id = id
        self.projectID = projectID; self.itemID = itemID; self.notebookID = notebookID
    }
}

public struct CompanionTaskBinding: Codable, Sendable, Equatable {
    public var requestID: UUID?
    public var notebookID: UUID
    public var target: CompanionTarget
    public var title: String
    public var anchors: [WorkIntent.Anchor]
    public init(notebookID: UUID, target: CompanionTarget, title: String, anchors: [WorkIntent.Anchor], requestID: UUID? = nil) {
        self.requestID = requestID
        self.notebookID = notebookID; self.target = target; self.title = title; self.anchors = anchors
    }
}
