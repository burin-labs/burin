import Foundation

/// Unique identifier for a single editor instance / collaborator.
/// Generated once per app launch, persisted across sessions.
public struct SiteID: Codable, Hashable, Comparable, Sendable, CustomStringConvertible {
    public let value: String

    public var description: String { value }

    public init(_ value: String) {
        self.value = value
    }

    /// Generate a random 8-character hex site ID.
    public static func generate() -> SiteID {
        let bytes = (0..<4).map { _ in UInt8.random(in: 0...255) }
        return SiteID(bytes.map { String(format: "%02x", $0) }.joined())
    }

    public static func < (lhs: SiteID, rhs: SiteID) -> Bool {
        lhs.value < rhs.value
    }
}
