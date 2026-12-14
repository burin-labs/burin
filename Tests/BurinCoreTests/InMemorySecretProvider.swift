import Foundation
@testable import BurinCore

actor InMemorySecretProvider: SecretProvider {
    private struct Key: Hashable {
        let namespace: String
        let name: String
    }

    private var storage: [Key: Data] = [:]

    nonisolated var providerName: String { "memory" }
    nonisolated var supportsVersions: Bool { false }

    func get(_ id: HarnSecretID) async throws -> Data {
        guard let data = storage[Key(namespace: id.namespace, name: id.name)] else {
            throw HarnSecretError.notFound(provider: providerName, id: id)
        }
        return data
    }

    func set(_ id: HarnSecretID, value: Data) async throws {
        storage[Key(namespace: id.namespace, name: id.name)] = value
    }

    func delete(_ id: HarnSecretID) async throws {
        storage.removeValue(forKey: Key(namespace: id.namespace, name: id.name))
    }

    func list(prefix: HarnSecretID) async throws -> [HarnSecretMeta] {
        return storage.keys
            .filter { $0.namespace == prefix.namespace && $0.name.hasPrefix(prefix.name) }
            .map { HarnSecretMeta(id: HarnSecretID(namespace: $0.namespace, name: $0.name), provider: providerName) }
            .sorted { $0.id.description < $1.id.description }
    }

    /// True when the suite is allowed to touch the real macOS Keychain.
    /// Opt-in via `BURIN_TEST_KEYCHAIN=1` so the default `swift test`
    /// developer run stays in-memory; hitting the real Keychain from
    /// xctest pops an "always allow" dialog every fresh rebuild because
    /// the test bundle's ad-hoc signature changes each time, and the
    /// Keychain ACL no longer matches.
    nonisolated static var useRealKeychain: Bool {
        BurinEnvironmentFlag.isEnabled(SystemCredentialAccessPolicy.testOptInEnvironmentKey)
    }
}
