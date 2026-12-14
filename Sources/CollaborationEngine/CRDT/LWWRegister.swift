import Foundation

/// Last-Writer-Wins Register. Each value is tagged with a Lamport timestamp and site ID.
/// On conflict, the higher timestamp wins. Ties broken by lexicographic site ID comparison.
public struct LWWRegister<T: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    public var value: T
    public var timestamp: UInt64
    public var site: String

    public init(_ value: T, timestamp: UInt64 = 0, site: String = "") {
        self.value = value
        self.timestamp = timestamp
        self.site = site
    }

    /// Set a new value with the given clock tick and site.
    public mutating func set(_ newValue: T, timestamp: UInt64, site: String) {
        self.value = newValue
        self.timestamp = timestamp
        self.site = site
    }

    /// Merge with a remote register. Returns true if the remote value was adopted.
    @discardableResult
    public mutating func merge(remote: LWWRegister<T>) -> Bool {
        if remote.timestamp > timestamp ||
            (remote.timestamp == timestamp && remote.site > site) {
            value = remote.value
            timestamp = remote.timestamp
            site = remote.site
            return true
        }
        return false
    }

    // MARK: - Equatable (compares all fields)

    public static func == (lhs: LWWRegister<T>, rhs: LWWRegister<T>) -> Bool {
        lhs.value == rhs.value &&
            lhs.timestamp == rhs.timestamp &&
            lhs.site == rhs.site
    }
}
