//
//  HarnSessionSecretMemory.swift
//  BurinCore
//
//  Host-resolved provider credentials granted to a runtime process.
//

import Foundation

/// Where the broker grants credentials for default Keychain-backed launches
/// and explicit `env` chains.
///
/// That chain has no store to write into. Harn's `env` provider reads each value
/// from the resolving process's own environment, so a value written by a helper
/// dies with the helper. The broker keeps the value here instead, in this
/// process, and hands out the same opaque reference it would for a durable
/// store. When a Harn child is launched with that reference, it also gets the
/// value in the `env` provider's `HARN_SECRET_<NAMESPACE>_<NAME>` variable. The
/// Rust engine moves that variable into its session memory before scrubbing it,
/// so no tool subprocess inherits it.
final class HarnSessionSecretMemory: @unchecked Sendable {
    static let shared = HarnSessionSecretMemory()

    private let lock = NSLock()
    private var valuesByAccount: [String: String] = [:]

    /// Whether `environment` names the `env` provider in its secret chain.
    static func chainNamesEnvironment(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        (environment["HARN_SECRET_PROVIDERS"] ?? "")
            .split(separator: ",")
            .contains { $0.trimmingCharacters(in: .whitespaces).lowercased() == "env" }
    }

    static func runtimeHandoff(
        payload: [String: String], requestedChain: String, runtimeChain: String
    ) -> [String: String] {
        var chain = runtimeChain
        if requestedChain.isEmpty, runtimeChain == "keyring", !payload.isEmpty {
            // The engine captures payloads into private memory before launching
            // tools. Saved connector secrets retain their Keychain fallback.
            chain = "env,keyring"
        }
        guard chainNamesEnvironment(["HARN_SECRET_PROVIDERS": chain]) else { return [:] }
        return payload.merging(["HARN_SECRET_PROVIDERS": chain]) { _, new in new }
    }

    func grant(_ credentialsByAccount: [String: String]) {
        lock.withLock { valuesByAccount.merge(credentialsByAccount) { _, new in new } }
    }

    func revoke(_ accounts: [String]) {
        lock.withLock {
            for account in accounts { valuesByAccount.removeValue(forKey: account) }
        }
    }

    /// The `env` provider variables for every reference in `environment` that
    /// this process granted.
    func payloadEnvironment(forReferencesIn environment: [String: String]) -> [String: String] {
        let prefix = HarnProviderCredentialBroker.referencePrefix
        return lock.withLock {
            environment.values.reduce(into: [String: String]()) { payload, value in
                guard value.hasPrefix(prefix) else { return }
                let account = String(value.dropFirst(prefix.count))
                guard let secret = valuesByAccount[account] else { return }
                payload[HarnProviderCredentialBroker.secretEnvironmentKey(for: account)] = secret
            }
        }
    }
}
