import Foundation

public enum CanvasCommentState: String, Codable, Equatable, Sendable {
    case open
    case resolved
}

/// Last-write stamp for a single comment field: a Lamport timestamp plus the
/// writing site. Comment fields are stored as plain values rather than
/// `LWWRegister`-wrapped ones (to keep every reader using `comment.body` etc.),
/// so this carries the LWW clock for those fields on the side. Comparison
/// mirrors `LWWRegister.merge`: higher timestamp wins, ties broken by the
/// lexicographically greater site id.
public struct CommentFieldStamp: Codable, Equatable, Sendable {
    public var timestamp: UInt64
    public var site: String

    public init(timestamp: UInt64 = 0, site: String = "") {
        self.timestamp = timestamp
        self.site = site
    }

    /// Whether an incoming write with `(timestamp, site)` supersedes this stamp.
    public func supersededBy(timestamp: UInt64, site: String) -> Bool {
        timestamp > self.timestamp ||
            (timestamp == self.timestamp && site > self.site)
    }
}

public struct CanvasCommentAnchor: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var elementIds: [String]

    public init(x: Double, y: Double, elementIds: [String] = []) {
        self.x = x
        self.y = y
        self.elementIds = elementIds
    }
}

public struct CanvasComment: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public var canvasId: String
    public var body: String
    public var anchor: CanvasCommentAnchor
    public var state: CanvasCommentState
    public var threadId: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var createdBySite: String
    public var isDeleted: Bool

    /// Per-field last-write stamps for client-side LWW conflict resolution,
    /// keyed by the mutable field name ("body", "state", "threadId",
    /// "isDeleted"). A missing entry is treated as the zero stamp so any real
    /// write wins. Kept per field (not a single comment-level stamp) because a
    /// single stamp diverges when two fields are written concurrently: the
    /// later-stamped field write would suppress an unrelated earlier write in
    /// one arrival order but not the other.
    public var fieldStamps: [String: CommentFieldStamp]

    public init(
        id: String = UUID().uuidString,
        canvasId: String,
        body: String,
        anchor: CanvasCommentAnchor,
        state: CanvasCommentState = .open,
        threadId: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        createdBySite: String,
        isDeleted: Bool = false,
        fieldStamps: [String: CommentFieldStamp] = [:]
    ) {
        self.id = id
        self.canvasId = canvasId
        self.body = body
        self.anchor = anchor
        self.state = state
        self.threadId = threadId
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.createdBySite = createdBySite
        self.isDeleted = isDeleted
        self.fieldStamps = fieldStamps
    }

    public var isResolved: Bool {
        state == .resolved
    }

    enum CodingKeys: String, CodingKey {
        case id, canvasId, body, anchor, state, threadId
        case createdAt, updatedAt, createdBySite, isDeleted, fieldStamps
    }

    // Custom decode so comments persisted before per-field LWW stamps existed
    // (no `fieldStamps` key) still load, defaulting to an empty stamp map.
    // Encoding stays synthesized from CodingKeys.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        canvasId = try container.decode(String.self, forKey: .canvasId)
        body = try container.decode(String.self, forKey: .body)
        anchor = try container.decode(CanvasCommentAnchor.self, forKey: .anchor)
        state = try container.decode(CanvasCommentState.self, forKey: .state)
        threadId = try container.decodeIfPresent(String.self, forKey: .threadId)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        createdBySite = try container.decode(String.self, forKey: .createdBySite)
        isDeleted = try container.decode(Bool.self, forKey: .isDeleted)
        fieldStamps = try container.decodeIfPresent(
            [String: CommentFieldStamp].self, forKey: .fieldStamps
        ) ?? [:]
    }
}
