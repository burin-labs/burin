//
//  KeychainCredentialStore.swift
//  BurinCore
//
//  Apple Keychain-backed credential store. Holds the same SecItemCopyMatching
//  / SecItemAdd / SecItemDelete implementation that the original monolithic
//  CredentialService.swift used. Split out so the cross-platform facade can
//  pick this backend at compile time when Security is available, and pick
//  FileCredentialStore otherwise.
//
//  Legacy service migration (com.burin.code → com.burin, com.burin.tui →
//  com.burin) is best-effort: on first access this walks the legacy service
//  identifiers and copies any entries into the canonical one, then removes
//  the originals so there is no long-term drift. A sentinel file at
//  `<user-config>/keychain-migration-done` records that we have already
//  walked the legacy services so we do not issue fresh SecItemCopyMatching
//  calls on every process launch. Those legacy reads can pop a Keychain
//  ACL dialog whenever a fresh ad-hoc-signed dev build or xctest bundle
//  changes the caller's code signature. After the first run, the sentinel
//  skips the legacy scan entirely.
//

#if canImport(Security)

import Foundation
import Security

private let keychainLogger = BurinLogger(subsystem: "com.burin.code", category: "KeychainCredentialStore")

internal final class KeychainCredentialStore: CredentialStoreBackend {

    private static let legacyServices = ["com.burin.code", "com.burin.tui"]
    private static let migrationSentinelFilename = "keychain-migration-done"

    private let service: String
    private let lock = NSLock()
    private var didMigrate = false

    init(service: String) {
        self.service = service
    }

    // MARK: - Public API

    func get(_ account: String) -> String? {
        guard !SystemCredentialAccessPolicy.isDisabled() else { return nil }
        migrateLegacyOnce()
        return loadValue(service: service, account: account)
    }

    func set(_ account: String, value: String) {
        guard !SystemCredentialAccessPolicy.isDisabled() else { return }
        migrateLegacyOnce()
        saveValue(service: service, account: account, value: value)
    }

    func delete(_ account: String) {
        guard !SystemCredentialAccessPolicy.isDisabled() else { return }
        migrateLegacyOnce()
        deleteEntry(service: service, account: account)
    }

    func listAccounts() -> [String] {
        guard !SystemCredentialAccessPolicy.isDisabled() else { return [] }
        migrateLegacyOnce()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return [] }
        if let items = result as? [[String: Any]] {
            return items.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
        }
        return []
    }

    // MARK: - Keychain internals

    private func loadValue(service: String, account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Returns true only when SecItemAdd reports errSecSuccess. The legacy
    /// migration path relies on this to gate its destructive delete on a
    /// confirmed canonical write rather than blindly assuming the save
    /// landed. Marked @discardableResult because the public `set` path does
    /// not care about the result.
    @discardableResult
    private func saveValue(service: String, account: String, value: String) -> Bool {
        deleteEntry(service: service, account: account)
        let query = Self.addQuery(service: service, account: account, value: value)
        let status = SecItemAdd(query as CFDictionary, nil)
        if status != errSecSuccess {
            keychainLogger.error("Failed to save credential for \(account): \(status)")
            return false
        }
        return true
    }

    /// The attributes every item is written with. The Rust TUI writer
    /// (`crates/burin-tui/host/src/credentials/macos_keychain.rs`) sends the
    /// same set; `KeychainCredentialStoreTests` and its Rust twin assert the
    /// identical triple so the two surfaces cannot drift apart silently.
    ///
    /// `kSecAttrAccessible` is pinned to `AfterFirstUnlockThisDeviceOnly`.
    /// On the macOS file-based login keychain (the only store an unentitled
    /// binary can reach; the data-protection keychain answers
    /// errSecMissingEntitlement) the attribute is accepted and ignored: the
    /// item is stored without a protection class and remains backup-eligible,
    /// and the readback carries no `pdmn`. The pin is still worth sending
    /// because it is the class both surfaces would inherit if the store ever
    /// moved to the data-protection keychain. saveValue deletes before adding
    /// so an older item takes the current attribute set on its next write.
    static func addQuery(service: String, account: String, value: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
    }

    private func deleteEntry(service: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            keychainLogger.error("Failed to delete credential for \(account): \(status)")
        }
    }

    /// Walk the legacy com.burin.code and com.burin.tui services and move
    /// any entries into com.burin. Runs once per process; subsequent
    /// processes skip the scan after a sentinel file is written, so
    /// rebuilt binaries with fresh code signatures don't trigger
    /// SecItemCopyMatching against the legacy services and pop a Keychain
    /// ACL dialog.
    private func migrateLegacyOnce() {
        runMigrationOnce { self.performLegacyMigration() }
    }

    /// Run `body` exactly once across the lifetime of this store, holding
    /// `lock` for the entire first run. Any concurrent caller blocks on the
    /// lock until that first run completes, so a thread that observes
    /// `didMigrate == true` is guaranteed every side effect of `body`
    /// (e.g. the legacy → canonical copy) is already visible. Setting the
    /// flag before releasing the lock — rather than before the work — closes
    /// the check-then-act race where a second thread could read the canonical
    /// service before the migrator had populated it.
    ///
    /// `body` must not re-enter `lock`; the keychain helpers it calls are
    /// lock-free, so this stays deadlock-free.
    internal func runMigrationOnce(_ body: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !didMigrate else { return }
        didMigrate = true
        body()
    }

    private func performLegacyMigration() {
        if migrationSentinelExists() { return }

        let allSucceeded = Self.migrateLegacy(
            legacyServices: Self.legacyServices,
            canonicalService: service,
            primitives: MigrationPrimitives(
                listAccounts: { self.listAccounts(service: $0) },
                loadValue: { self.loadValue(service: $0, account: $1) },
                saveValue: { self.saveValue(service: $0, account: $1, value: $2) },
                deleteEntry: { self.deleteEntry(service: $0, account: $1) }
            )
        )

        // Only record the migration as done when every legacy account was
        // fully copied into the canonical service. If a write was rejected
        // (e.g. a transiently-locked keychain, or an ACL mismatch on a
        // freshly resigned binary) we leave the sentinel unwritten so the
        // next launch retries instead of permanently abandoning the entry.
        if allSucceeded {
            writeMigrationSentinel()
        }
    }

    /// Pure migration decision logic, factored out of `migrateLegacyOnce`
    /// so it can be unit-tested with in-memory fakes that simulate a
    /// failing keychain write. Copies each legacy account into the
    /// canonical service and deletes the legacy entry ONLY once the
    /// canonical copy is confirmed readable via a post-write re-read.
    /// Gating the destructive delete on confirmed write success (rather
    /// than on the legacy read succeeding) prevents losing the only copy
    /// of a credential when SecItemAdd fails silently. Returns true only
    /// when every legacy account was fully migrated, so the caller can
    /// withhold the migration sentinel and retry on the next launch.
    /// The keychain primitives `migrateLegacy` operates on, bundled into one
    /// value so the helper stays under the parameter-count limit and remains
    /// unit-testable with in-memory fakes.
    struct MigrationPrimitives {
        let listAccounts: (_ service: String) -> [String]
        let loadValue: (_ service: String, _ account: String) -> String?
        let saveValue: (_ service: String, _ account: String, _ value: String) -> Bool
        let deleteEntry: (_ service: String, _ account: String) -> Void
    }

    static func migrateLegacy(
        legacyServices: [String],
        canonicalService: String,
        primitives: MigrationPrimitives
    ) -> Bool {
        var allSucceeded = true
        for legacyService in legacyServices {
            for account in primitives.listAccounts(legacyService) {
                guard let value = primitives.loadValue(legacyService, account) else { continue }
                if primitives.loadValue(canonicalService, account) == nil {
                    _ = primitives.saveValue(canonicalService, account, value)
                }
                // Confirm the canonical copy is present before destroying
                // the sole legacy copy. A re-read after the (possibly
                // failed) write decouples delete-eligibility from the
                // legacy read having succeeded.
                if primitives.loadValue(canonicalService, account) != nil {
                    primitives.deleteEntry(legacyService, account)
                } else {
                    allSucceeded = false
                }
            }
        }
        return allSucceeded
    }

    private func listAccounts(service: String) -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return [] }
        if let items = result as? [[String: Any]] {
            return items.compactMap { $0[kSecAttrAccount as String] as? String }
        }
        return []
    }

    // MARK: - Migration sentinel

    private func migrationSentinelPath() -> String {
        let directory = BurinPlatformPaths.userConfigDirectory
        return (directory as NSString).appendingPathComponent(Self.migrationSentinelFilename)
    }

    private func migrationSentinelExists() -> Bool {
        FileManager.default.fileExists(atPath: migrationSentinelPath())
    }

    private func writeMigrationSentinel() {
        let path = migrationSentinelPath()
        let directory = (path as NSString).deletingLastPathComponent
        do {
            if !FileManager.default.fileExists(atPath: directory) {
                try FileManager.default.createDirectory(
                    atPath: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
            try Data().write(to: URL(fileURLWithPath: path), options: [.atomic])
        } catch {
            keychainLogger.error(
                "Failed to write keychain migration sentinel at \(path): \(error.localizedDescription)"
            )
        }
    }
}

#endif
