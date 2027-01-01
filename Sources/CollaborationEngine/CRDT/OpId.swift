import Foundation

/// Globally unique operation identifier: Lamport counter + site ID.
/// Deterministic total order: compare by counter first, break ties by site ID.
/// Formerly `ElementID` in CanvasCore — consolidated here for DRY reuse
/// across both canvas and text CRDTs.
public struct OpId: Codable, Hashable, Comparable, Sendable, CustomStringConvertible {
    public let counter: UInt64
    public let site: String

    public init(counter: UInt64, site: String) {
        self.counter = counter
        self.site = site
    }

    /// String representation suitable for use as dictionary keys.
    public var stringKey: String { "\(counter)@\(site)" }

    public var description: String { stringKey }

    public static func < (lhs: OpId, rhs: OpId) -> Bool {
        if lhs.counter != rhs.counter { return lhs.counter < rhs.counter }
        return lhs.site < rhs.site
    }
}
