import Foundation
import XCTestReceipts

/// The one way a test makes a `UserDefaults` suite of its own.
///
/// A suite made here keeps its values in memory and never writes a plist. A
/// real suite cannot be cleaned up reliably: the preferences daemon writes an
/// emptied suite back to `~/Library/Preferences` a moment after its file is
/// deleted, so deleting the plist mid-test or at exit left an empty file behind
/// on every run, tens of thousands on a developer Mac (bc#10785).
public enum TestUserDefaults {
    /// Drop-in for `UserDefaults(suiteName:)`: the same name returns the same
    /// suite until it is deleted.
    public static func suite(_ name: String) -> UserDefaults? {
        Registry.shared.suite(named: name)
    }

    /// Drop a suite's values, so the next `suite(_:)` for its name starts empty.
    public static func deleteSuite(named name: String) {
        Registry.shared.delete(name)
    }

    private final class Registry: @unchecked Sendable {
        static let shared = Registry()

        private let lock = NSLock()
        private var suites: [String: MemoryUserDefaults] = [:]

        func suite(named name: String) -> UserDefaults? {
            lock.lock()
            defer { lock.unlock() }
            if let suite = suites[name] { return suite }
            guard let suite = MemoryUserDefaults(suiteName: name) else { return nil }
            suites[name] = suite
            return suite
        }

        func delete(_ name: String) {
            lock.lock()
            let suite = suites.removeValue(forKey: name)
            lock.unlock()
            suite?.removePersistentDomain(forName: name)
        }
    }
}
