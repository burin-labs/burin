import Foundation

/// A single item in the YATA sequence — represents one or more consecutive characters
/// from the same site, with run-length encoding.
public struct TextItem: Codable, Sendable, Equatable {
    /// ID of the first character in this span.
    public let id: OpId

    /// Left neighbor at insertion time (nil for first item in document).
    public let originLeft: OpId?

    /// Right neighbor at insertion time (nil if inserted at end).
    public let originRight: OpId?

    /// The text content. Empty string if all characters are deleted.
    public internal(set) var content: String

    /// Total character count (including deleted characters, for ID-space continuity).
    public internal(set) var length: Int

    /// How many characters in this span have been deleted (tombstoned).
    public internal(set) var deletedCount: Int

    /// Whether every character in this span has been deleted.
    public var isFullyDeleted: Bool { deletedCount == length }

    /// Number of characters visible to the user.
    public var visibleLength: Int { length - deletedCount }

    public init(
        id: OpId,
        originLeft: OpId?,
        originRight: OpId?,
        content: String,
        length: Int,
        deletedCount: Int = 0
    ) {
        self.id = id
        self.originLeft = originLeft
        self.originRight = originRight
        self.content = content
        self.length = length
        self.deletedCount = deletedCount
    }

    /// Get the OpId for a character at a specific offset within this item.
    public func opIdAt(offset: Int) -> OpId {
        OpId(counter: id.counter + UInt64(offset), site: id.site)
    }

    /// Whether this item contains the given OpId (any character in its range).
    public func contains(_ opId: OpId) -> Bool {
        opId.site == id.site &&
        opId.counter >= id.counter &&
        opId.counter < id.counter + UInt64(length)
    }

    /// Offset of the given OpId within this item, if it's contained.
    public func offset(of opId: OpId) -> Int? {
        guard contains(opId) else { return nil }
        return Int(opId.counter - id.counter)
    }
}
