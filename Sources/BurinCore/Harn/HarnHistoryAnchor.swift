import Foundation

/// A displayed message's identity in Harn's canonical history. The runtime
/// resolves this identity to an acknowledged boundary before creating a child.
public struct HarnHistoryAnchor: Codable, Sendable, Equatable {
    public let sessionId: String
    public let sourceEventId: String

    public init(sessionId: String, sourceEventId: String) {
        self.sessionId = sessionId
        self.sourceEventId = sourceEventId
    }
}
