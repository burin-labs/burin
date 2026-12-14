import Foundation
import CollaborationEngine

/// Type-erased Codable value for property changes in operations.
public enum CodableValue: Codable, Equatable, Sendable {
    case string(String)
    case double(Double)
    case bool(Bool)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let v = try? container.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? container.decode(Double.self) {
            self = .double(v)
        } else {
            self = .string(try container.decode(String.self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let v): try container.encode(v)
        case .double(let v): try container.encode(v)
        case .bool(let v): try container.encode(v)
        }
    }

    public var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    public var doubleValue: Double? {
        if case .double(let v) = self { return v }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let v) = self { return v }
        return nil
    }
}

/// Metadata summary for listing canvases without loading full state.
public struct CanvasMeta: Codable, Identifiable, Sendable {
    public let id: String
    public var name: String
    public var associatedPath: String?
    public let createdAt: Date
    public var updatedAt: Date
    public var lastCompactedClock: UInt64
    public var siteId: String

    public init(
        id: String,
        name: String,
        associatedPath: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        lastCompactedClock: UInt64 = 0,
        siteId: String = ""
    ) {
        self.id = id
        self.name = name
        self.associatedPath = associatedPath
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastCompactedClock = lastCompactedClock
        self.siteId = siteId
    }
}

/// The full canvas document with all elements and CRDT state.
public struct CanvasDocumentData: Codable, Sendable {
    public var id: String
    public var name: String
    public var associatedPath: String?
    public var siteId: String
    public var clock: LamportClock
    public var elements: [String: CanvasElement]
    public var comments: [String: CanvasComment]
    public var createdAt: Date
    public var updatedAt: Date
    public var viewportX: Double
    public var viewportY: Double
    public var viewportZoom: Double

    public init(
        id: String = UUID().uuidString,
        name: String = "Untitled Canvas",
        associatedPath: String? = nil,
        siteId: String = "",
        clock: LamportClock = LamportClock(0),
        elements: [String: CanvasElement] = [:],
        comments: [String: CanvasComment] = [:],
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        viewportX: Double = 0,
        viewportY: Double = 0,
        viewportZoom: Double = 1.0
    ) {
        self.id = id
        self.name = name
        self.associatedPath = associatedPath
        self.siteId = siteId
        self.clock = clock
        self.elements = elements
        self.comments = comments
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.viewportX = viewportX
        self.viewportY = viewportY
        self.viewportZoom = viewportZoom
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case associatedPath
        case siteId
        case clock
        case elements
        case comments
        case createdAt
        case updatedAt
        case viewportX
        case viewportY
        case viewportZoom
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        associatedPath = try container.decodeIfPresent(String.self, forKey: .associatedPath)
        siteId = try container.decode(String.self, forKey: .siteId)
        clock = try container.decode(LamportClock.self, forKey: .clock)
        elements = try container.decode([String: CanvasElement].self, forKey: .elements)
        comments = try container.decodeIfPresent([String: CanvasComment].self, forKey: .comments) ?? [:]
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        viewportX = try container.decode(Double.self, forKey: .viewportX)
        viewportY = try container.decode(Double.self, forKey: .viewportY)
        viewportZoom = try container.decode(Double.self, forKey: .viewportZoom)
    }

    /// All non-deleted elements sorted by z-index.
    public var visibleElements: [CanvasElement] {
        elements.values
            .filter { !$0.isDeleted.value }
            .sorted { $0.zIndex.value < $1.zIndex.value }
    }

    public var visibleComments: [CanvasComment] {
        comments.values
            .filter { !$0.isDeleted }
            .sorted {
                if $0.updatedAt == $1.updatedAt { return $0.id < $1.id }
                return $0.updatedAt < $1.updatedAt
            }
    }

    /// Next fractional z-index for placing a new element on top.
    public var nextZIndex: Double {
        let maxZ = elements.values
            .filter { !$0.isDeleted.value }
            .map { $0.zIndex.value }
            .max() ?? 0
        return maxZ + 1
    }

    /// Generate the next element ID and advance the clock.
    public mutating func nextElementID() -> ElementID {
        let counter = clock.tick()
        return ElementID(counter: counter, site: siteId)
    }
}
