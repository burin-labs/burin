import Foundation

/// A single CRDT operation on a text document.
public enum TextOp: Codable, Sendable, Equatable {
    case insert(InsertOp)
    case delete(DeleteOp)

    /// The site that generated this operation.
    public var site: String {
        switch self {
        case .insert(let op): return op.id.site
        case .delete(let op): return op.site
        }
    }

    /// The Lamport counter of this operation.
    public var counter: UInt64 {
        switch self {
        case .insert(let op): return op.id.counter
        case .delete(let op): return op.counter
        }
    }
}

/// Insert one or more characters after a specific position in the CRDT.
public struct InsertOp: Codable, Sendable, Equatable {
    /// Unique ID of the first inserted character.
    public let id: OpId

    /// The character immediately to the left at insertion time (nil = start of document).
    public let originLeft: OpId?

    /// The character immediately to the right at insertion time (nil = end of document).
    public let originRight: OpId?

    /// The text being inserted.
    public let text: String

    public init(id: OpId, originLeft: OpId?, originRight: OpId?, text: String) {
        self.id = id
        self.originLeft = originLeft
        self.originRight = originRight
        self.text = text
    }
}

/// Delete one or more characters identified by their OpIds.
public struct DeleteOp: Codable, Sendable, Equatable {
    /// IDs of the first character of each contiguous range being deleted.
    public let targets: [DeleteTarget]

    /// Site that performed the deletion.
    public let site: String

    /// Lamport counter of the delete operation.
    public let counter: UInt64

    public init(targets: [DeleteTarget], site: String, counter: UInt64) {
        self.targets = targets
        self.site = site
        self.counter = counter
    }
}

/// A contiguous range of characters to delete, identified by starting OpId and count.
public struct DeleteTarget: Codable, Sendable, Equatable {
    /// OpId of the first character in the range.
    public let id: OpId

    /// Number of consecutive characters to delete (from the same site, sequential counters).
    public let count: Int

    public init(id: OpId, count: Int) {
        self.id = id
        self.count = count
    }
}

/// What changed from the editor's perspective after applying a remote operation.
/// Positions are in visible character indices.
public enum VisibleChange: Sendable, Equatable {
    case insert(at: Int, text: String)
    case delete(at: Int, length: Int)
}
