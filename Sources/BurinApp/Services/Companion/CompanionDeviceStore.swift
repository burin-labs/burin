import BurinCore
import Foundation

/// Paired companion devices. Names and timestamps live in
/// `~/.burin/companion/devices.json` (mode 0600); each device's secret lives
/// in the IDE's credential store (`CredentialService`), never in that file.
/// Credential calls can block on a system prompt, so callers run them off the
/// main thread.
struct CompanionDeviceStore: Sendable {
    struct Device: Codable, Identifiable, Equatable, Sendable {
        var id: String
        var name: String
        var pairedAt: Date
        var lastSeenAt: Date
    }

    /// Follows the IDE's state root, so a redirected `BURIN_HOME` or a test
    /// sandbox relocates pairings with everything else.
    private var url: URL {
        URL(fileURLWithPath: BurinPlatformPaths.burinDirectory, isDirectory: true).appendingPathComponent("companion/devices.json")
    }

    /// Saves, touches, and removals each read and rewrite the whole device
    /// list; one lock makes those read-modify-writes whole.
    private static let writeLock = NSLock()

    private static func account(_ deviceID: String) -> String { "companion-device:\(deviceID)" }
    private static func stagedAccount(_ deviceID: String) -> String { "companion-device-staged:\(deviceID)" }

    func devices() -> [Device] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([Device].self, from: data)) ?? []
    }

    /// The secret issued to `deviceID` at pairing, if it is still paired.
    func secret(deviceID: String) -> Data? {
        guard devices().contains(where: { $0.id == deviceID }),
              let encoded = CredentialService.shared.get(Self.account(deviceID)) else { return nil }
        return Data(base64Encoded: encoded)
    }

    /// Holds a secret issued to a pairing attempt beside, never over, the
    /// device's current secret. Returns false when the store did not keep it.
    func stage(deviceID: String, secret: Data) -> Bool {
        Self.writeLock.lock()
        defer { Self.writeLock.unlock() }
        let encoded = secret.base64EncodedString()
        CredentialService.shared.set(Self.stagedAccount(deviceID), value: encoded)
        return CredentialService.shared.get(Self.stagedAccount(deviceID)) == encoded
    }

    /// The device confirmed it kept `secret`: it replaces any earlier pairing.
    /// Returns false when Forget or a newer attempt replaced the staged secret,
    /// or when the store failed. A store failure unpairs the device, so its
    /// next reconnect asks to pair again instead of failing against a secret
    /// only one side holds.
    func commitStaged(deviceID: String, name: String, secret: Data) -> Bool {
        Self.writeLock.lock()
        defer { Self.writeLock.unlock() }
        let encoded = secret.base64EncodedString()
        guard CredentialService.shared.get(Self.stagedAccount(deviceID)) == encoded else { return false }
        CredentialService.shared.delete(Self.stagedAccount(deviceID))
        CredentialService.shared.set(Self.account(deviceID), value: encoded)
        var all = devices().filter { $0.id != deviceID }
        all.append(Device(id: deviceID, name: name, pairedAt: Date(), lastSeenAt: Date()))
        guard CredentialService.shared.get(Self.account(deviceID)) == encoded,
              write(all), devices().contains(where: { $0.id == deviceID }) else {
            unpair(deviceID)
            return false
        }
        return true
    }

    /// Drops one attempt's staged secret, leaving a newer attempt's alone.
    func discardStaged(deviceID: String, secret: Data) {
        Self.writeLock.lock()
        defer { Self.writeLock.unlock() }
        guard CredentialService.shared.get(Self.stagedAccount(deviceID)) == secret.base64EncodedString() else { return }
        CredentialService.shared.delete(Self.stagedAccount(deviceID))
    }

    func touch(deviceID: String) {
        Self.writeLock.lock()
        defer { Self.writeLock.unlock() }
        write(devices().map { device in
            var device = device
            if device.id == deviceID { device.lastSeenAt = Date() }
            return device
        })
    }

    func remove(deviceID: String) {
        Self.writeLock.lock()
        defer { Self.writeLock.unlock() }
        CredentialService.shared.delete(Self.stagedAccount(deviceID))
        unpair(deviceID)
    }

    /// Callers hold `writeLock`.
    private func unpair(_ deviceID: String) {
        CredentialService.shared.delete(Self.account(deviceID))
        write(devices().filter { $0.id != deviceID })
    }

    @discardableResult
    private func write(_ devices: [Device]) -> Bool {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(devices) else { return false }
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            return false
        }
    }
}
