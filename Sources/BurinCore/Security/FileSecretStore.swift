//
//  FileSecretStore.swift
//  BurinCore
//
//  File-backed `SecretProvider`, the hermetic sibling of `HarnSecretProvider`.
//
//  The Rust host has offered a file-backed credential store since it grew
//  `BURIN_CREDENTIAL_STORE_PATH`, so a headless or sandboxed run could keep
//  secrets out of the login Keychain entirely. Swift had no equivalent for Harn
//  secrets: `HarnSecretProvider` builds its `SecItem` queries without
//  `kSecUseKeychain`, so every item lands in the default Keychain and a caller
//  could vary only the service *name*, never the *store*. That asymmetry is why
//  the opt-in test lane had to encode a per-run UUID into its service prefix
//  and still left residue behind.
//
//  Storage is a single owner-only JSON object under the same private-file
//  transaction the credential store uses, so concurrent lanes serialize on the
//  same lock rather than racing a half-written file.
//

import Foundation

public final class FileSecretStore: @unchecked Sendable, SecretProvider {
    public static let fileProviderName = "file"

    private let fileURL: URL
    private let directory: String
    private let transaction: FileTransaction
    private let lock = NSLock()

    public init(fileURL: URL) {
        self.fileURL = fileURL
        self.directory = fileURL.deletingLastPathComponent().path
        self.transaction = FileTransaction(privateResourceURL: fileURL)
    }

    public convenience init(path: String) {
        self.init(fileURL: URL(fileURLWithPath: path))
    }

    public var providerName: String {
        Self.fileProviderName
    }

    public var supportsVersions: Bool {
        false
    }

    public func get(_ id: HarnSecretID) async throws -> Data {
        let stored = try withStoreLock { try loadAll()[HarnSecretKey.storageKey(for: id)] }
        guard let stored else {
            throw HarnSecretError.notFound(provider: providerName, id: id)
        }
        guard let data = Data(base64Encoded: stored) else {
            throw HarnSecretError.backend(
                provider: providerName,
                message: "stored secret is not valid base64"
            )
        }
        return data
    }

    public func set(_ id: HarnSecretID, value: Data) async throws {
        try withStoreLock {
            var all = try loadAll()
            all[HarnSecretKey.storageKey(for: id)] = value.base64EncodedString()
            try writeAll(all)
        }
    }

    public func delete(_ id: HarnSecretID) async throws {
        try withStoreLock {
            var all = try loadAll()
            all.removeValue(forKey: HarnSecretKey.storageKey(for: id))
            try writeAll(all)
        }
    }

    public func list(prefix: HarnSecretID) async throws -> [HarnSecretMeta] {
        let all = try withStoreLock { try loadAll() }
        return all.keys
            .compactMap { HarnSecretKey.decodeStorageKey($0) }
            .filter { id in
                guard id.namespace == prefix.namespace,
                      id.name.hasPrefix(prefix.name) else {
                    return false
                }
                switch prefix.version {
                case .latest:
                    return true
                case .exact(let expected):
                    return id.version == .exact(expected)
                }
            }
            .map { HarnSecretMeta(id: $0, provider: providerName) }
            .sorted { $0.id.description < $1.id.description }
    }

    /// Removes every secret this store holds. The hermetic counterpart to
    /// `HarnSecretProvider.deleteAllCreatedItems()`, used by test teardown.
    public func deleteAll() throws {
        try withStoreLock {
            try writeAll([:])
        }
    }

    private func withStoreLock<Value>(_ body: () throws -> Value) throws -> Value {
        lock.lock()
        defer { lock.unlock() }
        do {
            return try transaction.withLock(body)
        } catch let error as HarnSecretError {
            throw error
        } catch {
            // Name the underlying cause. This backend is no longer test-only:
            // a headless host with no reachable system store serves every
            // provider credential from it, and "unavailable" gives the operator
            // nothing to act on when the real fault is a directory mode or a
            // full disk. Nothing here can carry a secret value — the error
            // comes from the filesystem layer, above any decoded content.
            throw HarnSecretError.backend(
                provider: providerName,
                message: "file secret store at \(fileURL.path) is unavailable: "
                    + "\(error.localizedDescription)"
            )
        }
    }

    /// Refuse a store this process does not exclusively own.
    ///
    /// The write path creates the file 0600 under a 0700 directory, but nothing
    /// stops a later `chmod` or a file planted by another account. Reading it
    /// anyway would serve provider credentials out of a world-readable file and
    /// report success, so the exposure would be invisible at exactly the moment
    /// it mattered. Checked on every read rather than once at construction: the
    /// mode can change under a long-lived process.
    ///
    /// A missing file is not an exposure. It is handled by the caller as an
    /// empty store, which is what a first run legitimately sees.
    static func ensureExclusivelyOwned(_ path: String) throws {
        let manager = FileManager.default
        guard manager.fileExists(atPath: path) else { return }
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try manager.attributesOfItem(atPath: path)
        } catch {
            throw HarnSecretError.backend(
                provider: fileProviderName,
                message: "the secret store file's ownership could not be read at \(path)"
            )
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue,
              let owner = (attributes[.ownerAccountID] as? NSNumber)?.uint32Value else {
            throw HarnSecretError.backend(
                provider: fileProviderName,
                message: "the secret store must be a regular file with measured ownership and permissions"
            )
        }
        if permissions & 0o077 != 0 {
            throw HarnSecretError.backend(
                provider: fileProviderName,
                message: "the secret store at \(path) is readable beyond its owner "
                    + "(mode \(String(permissions & 0o777, radix: 8))); refusing to serve "
                    + "credentials from it. Restore owner-only access with chmod 600."
            )
        }
        if owner != geteuid() {
            throw HarnSecretError.backend(
                provider: fileProviderName,
                message: "the secret store at \(path) belongs to another account; refusing to "
                    + "serve credentials from it"
            )
        }
    }

    private func loadAll() throws -> [String: String] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return [:]
        }
        try Self.ensureExclusivelyOwned(fileURL.path)
        let data = try Data(contentsOf: fileURL)
        do {
            return try JSONDecoder().decode([String: String].self, from: data)
        } catch {
            throw HarnSecretError.backend(
                provider: providerName,
                message: "secret store file is not valid JSON"
            )
        }
    }

    private func writeAll(_ values: [String: String]) throws {
        try SecureDirectory.ensure(at: directory)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(values)
        // The 0700 directory keeps the atomic staging file private; the
        // completed file is tightened to 0600 before the lock is released.
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: fileURL.path
        )
    }
}
