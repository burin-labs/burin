//
//  HarnSecretProvider.swift
//  BurinCore
//
//  Swift-side secret provider backing Harn's local secret references with the
//  macOS Security framework. The storage contract mirrors the Rust-side
//  SecretProvider surface closely enough for host-bridged orchestrators:
//  key-based get/set/delete plus prefix listing, stable ids, and redacted
//  backend errors.
//

import Foundation
#if os(macOS)
import Darwin
#endif
#if canImport(Security)
import Security
#endif

public enum HarnSecretVersion: Codable, Equatable, Hashable, Sendable {
    case latest
    case exact(UInt64)
}

public struct HarnSecretID: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public let namespace: String
    public let name: String
    public let version: HarnSecretVersion

    public init(
        namespace: String,
        name: String,
        version: HarnSecretVersion = .latest
    ) {
        self.namespace = namespace
        self.name = name
        self.version = version
    }

    public var description: String {
        var rendered = namespace.isEmpty ? name : "\(namespace)/\(name)"
        if case .exact(let version) = version {
            rendered += "@\(version)"
        }
        return rendered
    }
}

public struct HarnSecretMeta: Codable, Equatable, Hashable, Sendable {
    public let id: HarnSecretID
    public let provider: String

    public init(id: HarnSecretID, provider: String) {
        self.id = id
        self.provider = provider
    }
}

public enum HarnSecretError: Error, Equatable, Sendable {
    case notFound(provider: String, id: HarnSecretID)
    case unsupported(provider: String, operation: String)
    case backend(provider: String, message: String)
    case invalidReference(String)
}

extension HarnSecretError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notFound(let provider, let id):
            return "\(provider): secret '\(id)' not found"
        case .unsupported(let provider, let operation):
            return "\(provider): operation '\(operation)' is unsupported"
        case .backend(let provider, let message):
            return "\(provider): \(message)"
        case .invalidReference(let reference):
            return "Invalid secret reference: \(reference)"
        }
    }
}

public protocol SecretProvider: Sendable {
    var providerName: String { get }
    var supportsVersions: Bool { get }

    func get(_ id: HarnSecretID) async throws -> Data
    func set(_ id: HarnSecretID, value: Data) async throws
    func delete(_ id: HarnSecretID) async throws
    func list(prefix: HarnSecretID) async throws -> [HarnSecretMeta]
}

public extension SecretProvider {
    func getString(_ id: HarnSecretID) async throws -> String {
        let data = try await get(id)
        guard let value = String(data: data, encoding: .utf8) else {
            throw HarnSecretError.backend(
                provider: providerName,
                message: "secret value is not valid UTF-8"
            )
        }
        return value
    }

    func setString(_ id: HarnSecretID, value: String) async throws {
        try await set(id, value: Data(value.utf8))
    }
}

public final class HarnSecretProvider: @unchecked Sendable, SecretProvider {
    public static let keychainProviderName = "keychain"
    public static let defaultServicePrefix = "com.burin-labs.burin-code.harn."
    static let keychainUnlockFlag: UInt32 = 1 << 0

    static func keychainStatusIsUnlocked(_ status: UInt32) -> Bool {
        status & keychainUnlockFlag != 0
    }

    #if os(macOS)
    private typealias KeychainStatusFunction = @convention(c) (
        OpaquePointer?,
        UnsafeMutablePointer<SecKeychainStatus>?
    ) -> OSStatus

    static func readDefaultKeychainStatus() -> (result: OSStatus, status: SecKeychainStatus) {
        var status: SecKeychainStatus = 0
        guard let security = dlopen(
            "/System/Library/Frameworks/Security.framework/Security",
            RTLD_LAZY
        ) else { return (errSecUnimplemented, status) }
        defer { dlclose(security) }
        guard let symbol = dlsym(security, "SecKeychainGetStatus") else {
            return (errSecUnimplemented, status)
        }
        let getStatus = unsafeBitCast(symbol, to: KeychainStatusFunction.self)
        return (getStatus(nil, &status), status)
    }

    #endif

    private let servicePrefix: String
    private let lock = NSLock()

    /// Namespaces this instance has written to, so teardown can delete exactly
    /// what it created without enumerating the whole Keychain.
    private var writtenNamespaces: Set<String> = []

    public init(servicePrefix: String = HarnSecretProvider.defaultServicePrefix) {
        if servicePrefix.hasSuffix(".") {
            self.servicePrefix = servicePrefix
        } else {
            self.servicePrefix = servicePrefix + "."
        }
    }

    public var providerName: String {
        Self.keychainProviderName
    }

    public var supportsVersions: Bool {
        false
    }

    /// Parses a `keychain://` reference into the secret id it names.
    ///
    /// The version marker is spelled `#v<number>`, and `#` is also the URL
    /// fragment delimiter, so `URLComponents` strips the marker before the
    /// version parser can see it. A bare `keychain://token#v4` therefore used
    /// to resolve to `.latest`: a silently *different* secret than the caller
    /// pinned, which rotation would then change underneath them with nothing
    /// reporting a problem. The version is split off the raw
    /// string first so both spellings of a pin mean the same thing, and every
    /// other piece of URL syntax this parser does not model is refused rather
    /// than discarded — a reference must never quietly mean less than it says.
    public static func parseReference(_ reference: String) throws -> HarnSecretID {
        let (locator, fragmentVersion) = try splitFragmentVersion(from: reference)

        guard let components = URLComponents(string: locator),
              components.scheme == keychainProviderName,
              components.query == nil,
              components.user == nil,
              components.password == nil else {
            throw HarnSecretError.invalidReference(reference)
        }

        let host = components.host ?? ""
        let trimmedPath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let namespace: String
        let nameComponent: String
        if !host.isEmpty && !trimmedPath.isEmpty {
            namespace = host
            nameComponent = trimmedPath
        } else if !host.isEmpty {
            namespace = ""
            nameComponent = host
        } else if !trimmedPath.isEmpty {
            namespace = ""
            nameComponent = trimmedPath
        } else {
            throw HarnSecretError.invalidReference(reference)
        }

        let (name, encodedVersion) = HarnSecretKey.splitVersion(nameComponent)
        guard !name.isEmpty else {
            throw HarnSecretError.invalidReference(reference)
        }

        let version: HarnSecretVersion
        if let fragmentVersion {
            // Carrying both spellings at once is ambiguous, not redundant:
            // one of the two pins would have to lose silently.
            guard encodedVersion == .latest else {
                throw HarnSecretError.invalidReference(reference)
            }
            version = fragmentVersion
        } else {
            version = encodedVersion
        }
        return HarnSecretID(namespace: namespace, name: name, version: version)
    }

    /// Splits a trailing `#v<number>` version marker off a raw reference.
    ///
    /// Any bare `#` in a reference is the URL fragment delimiter — a literal
    /// `#` inside a secret name has to be percent-encoded to reach this parser
    /// at all — so the first one starts the fragment, and a version is the only
    /// fragment this parser knows how to mean. Anything else is refused here
    /// rather than dropped by `URLComponents` further down.
    private static func splitFragmentVersion(
        from reference: String
    ) throws -> (locator: String, version: HarnSecretVersion?) {
        guard let marker = reference.firstIndex(of: "#") else {
            return (reference, nil)
        }
        let fragment = reference[reference.index(after: marker)...]
        guard fragment.hasPrefix("v"), let version = UInt64(fragment.dropFirst()) else {
            throw HarnSecretError.invalidReference(reference)
        }
        return (String(reference[..<marker]), .exact(version))
    }

    public func get(_ id: HarnSecretID) async throws -> Data {
        #if canImport(Security)
        try ensureSystemCredentialAccess(operation: "get")
        return try withProviderLock {
            var result: AnyObject?
            let status = SecItemCopyMatching(
                makeQuery(for: id, returnData: true, matchLimit: kSecMatchLimitOne) as CFDictionary,
                &result
            )
            if status == errSecItemNotFound {
                throw HarnSecretError.notFound(provider: providerName, id: id)
            }
            guard status == errSecSuccess, let data = result as? Data else {
                throw sanitizedBackendError(operation: "read", status: status)
            }
            return data
        }
        #else
        throw unsupportedPlatformError(operation: "get")
        #endif
    }

    public func set(_ id: HarnSecretID, value: Data) async throws {
        #if canImport(Security)
        try ensureSystemCredentialAccess(operation: "set")
        try withProviderLock {
            let addQuery = makeQuery(for: id, value: value)
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            switch addStatus {
            case errSecSuccess:
                writtenNamespaces.insert(id.namespace)
                return
            case errSecDuplicateItem:
                writtenNamespaces.insert(id.namespace)
                let attributes = [kSecValueData as String: value]
                let updateStatus = SecItemUpdate(
                    makeQuery(for: id) as CFDictionary,
                    attributes as CFDictionary
                )
                guard updateStatus == errSecSuccess else {
                    throw sanitizedBackendError(operation: "write", status: updateStatus)
                }
            default:
                throw sanitizedBackendError(operation: "write", status: addStatus)
            }
        }
        #else
        throw unsupportedPlatformError(operation: "set")
        #endif
    }

    public func delete(_ id: HarnSecretID) async throws {
        #if canImport(Security)
        try ensureSystemCredentialAccess(operation: "delete")
        try withProviderLock {
            let status = SecItemDelete(makeQuery(for: id) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw sanitizedBackendError(operation: "delete", status: status)
            }
        }
        #else
        throw unsupportedPlatformError(operation: "delete")
        #endif
    }

    public func list(prefix: HarnSecretID) async throws -> [HarnSecretMeta] {
        #if canImport(Security)
        try ensureSystemCredentialAccess(operation: "list")
        return try withProviderLock {
            var result: AnyObject?
            let query = makeListQuery(namespace: prefix.namespace)
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound {
                return []
            }
            guard status == errSecSuccess else {
                throw sanitizedBackendError(operation: "list", status: status)
            }

            let items = (result as? [[String: Any]]) ?? []
            return items.compactMap { item in
                guard let account = item[kSecAttrAccount as String] as? String,
                      let decoded = decodeAccountName(account) else {
                    return nil
                }
                guard decoded.name.hasPrefix(prefix.name) else { return nil }
                switch prefix.version {
                case .latest:
                    break
                case .exact(let expected):
                    guard decoded.version == .exact(expected) else { return nil }
                }
                return HarnSecretMeta(
                    id: HarnSecretID(
                        namespace: prefix.namespace,
                        name: decoded.name,
                        version: decoded.version
                    ),
                    provider: providerName
                )
            }
            .sorted { lhs, rhs in
                lhs.id.description < rhs.id.description
            }
        }
        #else
        throw unsupportedPlatformError(operation: "list")
        #endif
    }

    /// Deletes every item this instance created, one Keychain service at a
    /// time, and forgets them.
    ///
    /// A caller that writes under a per-run service prefix has no other way to
    /// clean up: `SecItem` cannot match a service by prefix, and enumerating
    /// every generic password to filter by one is exactly the whole-Keychain
    /// scan that made an earlier keychain leak expensive to diagnose. Tracking the
    /// namespaces we actually wrote keeps teardown bounded by what the run
    /// created rather than by the size of the user's Keychain.
    ///
    public func deleteAllCreatedItems() throws {
        #if canImport(Security)
        try ensureSystemCredentialAccess(operation: "delete")
        try withProviderLock {
            for namespace in writtenNamespaces {
                try deleteEveryItem(inService: serviceName(namespace: namespace))
            }
            writtenNamespaces.removeAll()
        }
        #else
        throw unsupportedPlatformError(operation: "delete")
        #endif
    }

    #if canImport(Security)
    /// Removes every item under one Keychain service.
    ///
    /// `SecItemDelete` with a service but no account does **not** remove every
    /// match here: it reports `errSecSuccess` while leaving items behind, so a
    /// bulk delete looks like it worked and silently does not. Measured against
    /// the real login Keychain, a run that wrote 24 concurrent items plus 3
    /// namespaced ones left all 50 items in place. Enumerating the accounts and
    /// deleting each with the same service+account shape they were created with
    /// is the form that actually empties the service.
    private func deleteEveryItem(inService service: String) throws {
        var result: AnyObject?
        let listQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        let listStatus = SecItemCopyMatching(listQuery as CFDictionary, &result)
        if listStatus == errSecItemNotFound { return }
        guard listStatus == errSecSuccess else {
            throw sanitizedBackendError(operation: "list", status: listStatus)
        }

        for item in (result as? [[String: Any]]) ?? [] {
            guard let account = item[kSecAttrAccount as String] as? String else { continue }
            let deleteQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account
            ]
            let deleteStatus = SecItemDelete(deleteQuery as CFDictionary)
            guard deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound else {
                throw sanitizedBackendError(operation: "delete", status: deleteStatus)
            }
        }

        // Confirm the service is actually empty. The bug this replaced reported
        // success while leaving every item behind, so teardown verifies its own
        // effect rather than trusting a status code.
        var remaining: AnyObject?
        let verifyStatus = SecItemCopyMatching(listQuery as CFDictionary, &remaining)
        if verifyStatus == errSecItemNotFound { return }
        let leftover = ((remaining as? [[String: Any]]) ?? []).count
        guard verifyStatus == errSecSuccess, leftover == 0 else {
            throw HarnSecretError.backend(
                provider: providerName,
                message: "teardown left \(leftover) item(s) behind"
            )
        }
    }
    #endif

    private func serviceName(namespace: String) -> String {
        servicePrefix + HarnSecretKey.encodeComponent(namespace)
    }

    private func accountName(for id: HarnSecretID) -> String {
        HarnSecretKey.accountName(for: id)
    }

    private func decodeAccountName(_ raw: String) -> (name: String, version: HarnSecretVersion)? {
        HarnSecretKey.decodeAccountName(raw)
    }

    private func unsupportedPlatformError(operation: String) -> HarnSecretError {
        HarnSecretError.unsupported(provider: providerName, operation: operation)
    }

    private func ensureSystemCredentialAccess(operation: String) throws {
        if SystemCredentialAccessPolicy.isDisabled() {
            throw unsupportedPlatformError(operation: operation)
        }
    }

    private func withProviderLock<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    #if canImport(Security)
    private func makeQuery(
        for id: HarnSecretID,
        value: Data? = nil,
        returnData: Bool = false,
        matchLimit: CFString? = nil
    ) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName(namespace: id.namespace),
            kSecAttrAccount as String: accountName(for: id)
        ]
        if let value {
            query[kSecValueData as String] = value
        }
        if returnData {
            query[kSecReturnData as String] = true
        }
        if let matchLimit {
            query[kSecMatchLimit as String] = matchLimit
        }
        return query
    }

    private func makeListQuery(namespace: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName(namespace: namespace),
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
    }

    private func sanitizedBackendError(operation: String, status: Int32) -> HarnSecretError {
        HarnSecretError.backend(
            provider: providerName,
            message: "keychain \(operation) failed (status \(status))"
        )
    }
    #endif
}
