import Foundation

public struct CompanionHistoryRequest: Codable, Sendable, Equatable {
    public var id: UUID
    public var target: CompanionTarget
    public var beforeID: String?
    public init(target: CompanionTarget, beforeID: String? = nil, id: UUID = UUID()) {
        self.id = id; self.target = target; self.beforeID = beforeID
    }
}

public struct CompanionHistoryPage: Codable, Sendable, Equatable {
    public var requestID: UUID
    public var target: CompanionTarget
    public var entries: [CompanionEntry]
    public var hasMore: Bool
    public var sourceTruncated: Bool
    public var error: String?
    public init(requestID: UUID, target: CompanionTarget, entries: [CompanionEntry], hasMore: Bool, sourceTruncated: Bool, error: String? = nil) {
        self.requestID = requestID; self.target = target; self.entries = entries
        self.hasMore = hasMore; self.sourceTruncated = sourceTruncated; self.error = error
    }
}
