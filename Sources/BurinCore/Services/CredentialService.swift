//
//  CredentialService.swift
//  BurinCore
//
//  Cross-platform credential store shared by the IDE and Harn host
//  capabilities. On macOS it is backed by the process-independent
//  `com.burin` Keychain service; on Linux/Windows it is backed by a
//  0600 JSON file at $XDG_CONFIG_HOME/burin/credentials.json
//  (fallback ~/.config/burin/...).
//
//  The public API exposes `get`, `set`, `delete`, `listAccounts`, and
//  `effectiveValue(envKey:keychainAccount:fallback:)`. Env-first
//  precedence keeps eval harnesses and CI override behavior consistent.
//
//  BURIN_SKIP_KEYCHAIN=1 swaps in a no-op backend. The macOS Keychain ACL
//  is keyed on the binary's code signature, so fresh ad-hoc-signed dev
//  builds and xctest bundles can invalidate the ACL and pop a credential
//  dialog. XCTest processes are therefore denied by default; the dedicated
//  BURIN_TEST_KEYCHAIN=1 integration lane is the only test opt-in.
//

import Foundation

private let credentialsLogger = BurinLogger(subsystem: "com.burin.code", category: "CredentialService")

/// Internal backend contract implemented per-platform.
internal protocol CredentialStoreBackend: AnyObject {
    func get(_ account: String) -> String?
    func set(_ account: String, value: String)
    func delete(_ account: String)
    func listAccounts() -> [String]
}

/// No-op backend used when BURIN_SKIP_KEYCHAIN=1. Reports the store as
/// empty for every account so callers fall through to env vars / `.env`.
internal final class NoopCredentialStore: CredentialStoreBackend {
    func get(_ account: String) -> String? { nil }
    func set(_ account: String, value: String) {}
    func delete(_ account: String) {}
    func listAccounts() -> [String] { [] }
}

public final class CredentialService: @unchecked Sendable {

    public static let shared = CredentialService()

    /// Canonical service identifier used by IDE, CLI, and TUI.
    public static let keychainService = "com.burin"

    /// Environment variable that explicitly disables every credential store
    /// backend. XCTest processes are independently disabled by default.
    public static let skipKeychainEnvKey = SystemCredentialAccessPolicy.skipEnvironmentKey

    /// Points durable credentials at a file instead of the login Keychain.
    /// Matches the Rust host's variable of the same name, so a hermetic run
    /// configures both surfaces identically instead of one honouring the
    /// override and the other silently reaching for the Keychain.
    ///
    /// Test-only. Honoring it in a shipped build would let anything that can
    /// put a variable in this process's environment decide where every
    /// provider credential is read from and written to, which is an
    /// exfiltration seam rather than a redirect. A past audit put it behind
    /// `TestOnlyOverridePolicy`, the same gate the permission policy and the
    /// hooks settings path use.
    public static let storePathEnvKey = "BURIN_CREDENTIAL_STORE_PATH"

    private let backend: CredentialStoreBackend

    public init() {
        if Self.isKeychainDisabled() {
            self.backend = NoopCredentialStore()
            return
        }
        if let storePath = Self.configuredStorePath() {
            self.backend = FileCredentialStore(
                fileURL: URL(fileURLWithPath: storePath),
                logger: credentialsLogger
            )
            return
        }
        #if canImport(Security)
        self.backend = KeychainCredentialStore(service: Self.keychainService)
        #else
        self.backend = FileCredentialStore(logger: credentialsLogger)
        #endif
    }

    /// The configured file-backed store path, when set to a non-empty value
    /// and this build is allowed to honor test-only overrides.
    ///
    /// `allowsTestOnlyOverrides` is an explicit input rather than an ambient
    /// read so the release-build direction can be asserted: a test bundle is a
    /// DEBUG build, so the ambient gate is always open inside one.
    public static func configuredStorePath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        allowsTestOnlyOverrides: Bool = TestOnlyOverridePolicy.isAllowed()
    ) -> String? {
        guard allowsTestOnlyOverrides else { return nil }
        guard let raw = environment[storePathEnvKey] else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    internal init(backend: CredentialStoreBackend) {
        self.backend = backend
    }

    /// Public so callers can short-circuit their own keychain-touching paths
    /// when the user has asked us not to talk to the keychain.
    public static func isKeychainDisabled() -> Bool {
        SystemCredentialAccessPolicy.isDisabled()
    }

    public static func isKeychainDisabled(
        environment: [String: String],
        processName: String
    ) -> Bool {
        SystemCredentialAccessPolicy.isDisabled(
            environment: environment,
            processName: processName
        )
    }

    // MARK: - Public API

    public func get(_ account: String) -> String? {
        backend.get(account)
    }

    public func set(_ account: String, value: String) {
        backend.set(account, value: value)
    }

    public func delete(_ account: String) {
        backend.delete(account)
    }

    public func listAccounts() -> [String] {
        backend.listAccounts()
    }

    /// Merge Keychain/file entries with environment variables and a
    /// secondary lookup (typically .env file contents). Env vars always
    /// win — they exist so CI and eval harnesses can override cleanly.
    public func effectiveValue(
        envKey: String?,
        keychainAccount: String,
        fallback: [String: String] = [:]
    ) -> String? {
        if let envKey,
           let hit = CredentialPrecedence.resolve(
               envKeys: [envKey],
               processEnvironment: ProcessInfo.processInfo.environment,
               dotenv: fallback
           ) {
            return hit.value
        }
        if let stored = get(keychainAccount), !stored.isEmpty {
            return stored
        }
        return nil
    }
}
