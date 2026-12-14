import Foundation

/// Lamport logical clock for causal ordering of CRDT operations.
public struct LamportClock: Codable, Comparable, Hashable, Sendable {
    public private(set) var counter: UInt64

    public init(_ counter: UInt64 = 0) {
        self.counter = counter
    }

    /// Increment and return the new counter value.
    @discardableResult
    public mutating func tick() -> UInt64 {
        counter += 1
        return counter
    }

    /// Merge with a remote clock value, taking the max.
    public mutating func merge(remote: UInt64) {
        counter = max(counter, remote)
    }

    public static func < (lhs: LamportClock, rhs: LamportClock) -> Bool {
        lhs.counter < rhs.counter
    }
}
