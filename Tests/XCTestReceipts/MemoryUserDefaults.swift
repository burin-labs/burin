import Foundation

/// `UserDefaults` that holds its values in memory and never writes them. Every
/// typed getter and setter goes through these primitives, and a change posts
/// `UserDefaults.didChangeNotification` as a real suite does.
public class MemoryUserDefaults: UserDefaults {
    private let name: String
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    private var registered: [String: Any] = [:]

    override public init?(suiteName suitename: String?) {
        guard let suitename else { return nil }
        name = suitename
        super.init(suiteName: suitename)
    }

    override public func object(forKey defaultName: String) -> Any? {
        lock.lock()
        defer { lock.unlock() }
        return values[defaultName] ?? registered[defaultName]
    }

    override public func set(_ value: Any?, forKey defaultName: String) {
        change(defaultName) { $0[defaultName] = value }
    }

    // Not `set(nil, forKey:)`: on Linux that picks the `URL?` overload, which
    // calls back into `removeObject(forKey:)` forever.
    override public func removeObject(forKey defaultName: String) {
        change(defaultName) { $0[defaultName] = nil }
    }

    /// SwiftUI's stored settings observe their key, which a real suite announces itself.
    private func change(_ key: String, _ edit: (inout [String: Any]) -> Void) {
        #if canImport(ObjectiveC)
        willChangeValue(forKey: key)
        defer { didChangeValue(forKey: key) }
        #endif
        lock.lock()
        edit(&values)
        lock.unlock()
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }

    override public func register(defaults registrationDictionary: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }
        registered.merge(registrationDictionary) { $1 }
    }

    override public func dictionaryRepresentation() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return registered.merging(values) { $1 }
    }

    override public func persistentDomain(forName domainName: String) -> [String: Any]? {
        guard domainName == name else { return super.persistentDomain(forName: domainName) }
        lock.lock()
        defer { lock.unlock() }
        return values.isEmpty ? nil : values
    }

    override public func setPersistentDomain(_ domain: [String: Any], forName domainName: String) {
        guard domainName == name else { return super.setPersistentDomain(domain, forName: domainName) }
        lock.lock()
        values = domain
        lock.unlock()
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }

    override public func removePersistentDomain(forName domainName: String) {
        guard domainName == name else { return super.removePersistentDomain(forName: domainName) }
        lock.lock()
        values = [:]
        lock.unlock()
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }

    override public func synchronize() -> Bool { true }
}

#if canImport(ObjectiveC)
/// What `UserDefaults.standard` is in a test process: empty at the start, and gone
/// at the end.
///
/// The real one belongs to the program that runs the tests, so every test process
/// on the Mac would share it: all checkouts, all earlier runs and the processes
/// running side by side. A pane one test hid stayed hidden for every later test.
private final class TestProcessUserDefaults: MemoryUserDefaults {
    /// `UserDefaults` is safe to use from any thread, and so is the lock above.
    nonisolated(unsafe) static let shared: TestProcessUserDefaults = {
        let name = "burin-test-\(ProcessInfo.processInfo.processIdentifier)"
        guard let settings = TestProcessUserDefaults(suiteName: name) else { fatalError("No settings for \(name)") }
        return settings
    }()

    /// As in the real one, launch arguments win over saved values, and the system's
    /// own settings, such as language and appearance, come last.
    override func object(forKey defaultName: String) -> Any? {
        if let argument = volatileDomain(forName: UserDefaults.argumentDomain)[defaultName] { return argument }
        return super.object(forKey: defaultName) ?? Self.system.object(forKey: defaultName)
    }

    override func dictionaryRepresentation() -> [String: Any] {
        Self.system.dictionaryRepresentation()
            .merging(super.dictionaryRepresentation()) { $1 }
            .merging(volatileDomain(forName: UserDefaults.argumentDomain)) { $1 }
    }

    /// Nothing is ever saved under this name, so it answers with the system's settings alone.
    private nonisolated(unsafe) static let system: UserDefaults = {
        let name = "burin-test-system-\(ProcessInfo.processInfo.processIdentifier)"
        guard let settings = UserDefaults(suiteName: name) else { fatalError("No settings for \(name)") }
        return settings
    }()
}

/// Runs before XCTest starts, so no test and no code under test sees the real one.
@_cdecl("burin_install_test_settings")
public func installTestSettings() {
    guard let getter = class_getClassMethod(UserDefaults.self, NSSelectorFromString("standardUserDefaults")) else {
        fatalError("UserDefaults has no standardUserDefaults to replace")
    }
    let settings: @convention(block) (AnyObject) -> UserDefaults = { _ in TestProcessUserDefaults.shared }
    method_setImplementation(getter, imp_implementationWithBlock(settings))
}
#else
@_cdecl("burin_install_test_settings")
public func installTestSettings() {}
#endif
