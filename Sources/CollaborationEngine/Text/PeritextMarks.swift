import Foundation

// MARK: - Peritext mark data structures
//
// These types define the schema for rich-text formatting marks (bold, italic, links, etc.)
// in the CRDT. The mark RESOLUTION algorithm (computing active marks for a character range)
// is deferred until we add rich-text editing. Including the types now means the serialization
// format supports marks from day one — no migration needed later.
//
// Based on: https://www.inkandswitch.com/peritext/

/// Controls whether a mark automatically expands when text is inserted at its boundaries.
public enum ExpandMark: String, Codable, Sendable {
    /// Mark grows when text is inserted at or before the start anchor.
    case before

    /// Mark grows when text is inserted at or after the end anchor.
    case after

    /// Mark grows at both boundaries (typical for bold, italic).
    case both

    /// Mark never grows (typical for links, comments).
    case none
}

/// A formatting mark applied to a range of text.
///
/// Marks are operations in the CRDT, not properties of characters. Each mark has
/// start/end anchors (OpIds of characters), an expand policy, and a name/value pair.
public struct MarkOp: Codable, Sendable, Equatable {
    /// Unique ID of this mark operation (for LWW conflict resolution).
    public let id: OpId

    /// OpId of the character at the start of the marked range.
    public let start: OpId

    /// OpId of the character at the end of the marked range.
    public let end: OpId

    /// How this mark behaves when text is inserted at boundaries.
    public let expand: ExpandMark

    /// Mark type name (e.g., "bold", "italic", "link", "comment").
    public let name: String

    /// The value of the mark. Use `.null` to remove a previously applied mark.
    public let value: MarkValue

    public init(
        id: OpId,
        start: OpId,
        end: OpId,
        expand: ExpandMark,
        name: String,
        value: MarkValue
    ) {
        self.id = id
        self.start = start
        self.end = end
        self.expand = expand
        self.name = name
        self.value = value
    }
}

/// The value associated with a formatting mark.
public enum MarkValue: Codable, Sendable, Equatable {
    case bool(Bool)
    case string(String)
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let v = try? container.decode(Bool.self) {
            self = .bool(v)
        } else {
            self = .string(try container.decode(String.self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .bool(let v): try container.encode(v)
        case .string(let v): try container.encode(v)
        case .null: try container.encodeNil()
        }
    }
}
