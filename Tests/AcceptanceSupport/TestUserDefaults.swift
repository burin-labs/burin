import Foundation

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

/// `UserDefaults` that holds its suite's values in memory. Every typed getter
/// and setter goes through these primitives, and a change posts
/// `UserDefaults.didChangeNotification` as a real suite does.
private final class MemoryUserDefaults: UserDefaults {
    private let name: String
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    private var registered: [String: Any] = [:]

    override init?(suiteName suitename: String?) {
        guard let suitename else { return nil }
        name = suitename
        super.init(suiteName: suitename)
    }

    override func object(forKey defaultName: String) -> Any? {
        lock.lock()
        defer { lock.unlock() }
        return values[defaultName] ?? registered[defaultName]
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        lock.lock()
        values[defaultName] = value
        lock.unlock()
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }

    // Not `set(nil, forKey:)`: on Linux that picks the `URL?` overload, which
    // calls back into `removeObject(forKey:)` forever.
    override func removeObject(forKey defaultName: String) {
        lock.lock()
        values[defaultName] = nil
        lock.unlock()
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }

    override func register(defaults registrationDictionary: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }
        registered.merge(registrationDictionary) { $1 }
    }

    override func dictionaryRepresentation() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return registered.merging(values) { $1 }
    }

    override func persistentDomain(forName domainName: String) -> [String: Any]? {
        guard domainName == name else { return super.persistentDomain(forName: domainName) }
        lock.lock()
        defer { lock.unlock() }
        return values.isEmpty ? nil : values
    }

    override func setPersistentDomain(_ domain: [String: Any], forName domainName: String) {
        guard domainName == name else { return super.setPersistentDomain(domain, forName: domainName) }
        lock.lock()
        values = domain
        lock.unlock()
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }

    override func removePersistentDomain(forName domainName: String) {
        guard domainName == name else { return super.removePersistentDomain(forName: domainName) }
        lock.lock()
        values = [:]
        lock.unlock()
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }

    override func synchronize() -> Bool { true }
}
