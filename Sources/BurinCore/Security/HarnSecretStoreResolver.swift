import Foundation

/// Selects one durable backend for host storage, helper processes and VM reads.
public enum HarnSecretStoreResolver {
    /// Arbitrary paths remain test-only; production fallback has a fixed path.
    public static let storePathEnvironmentKey = "BURIN_HARN_SECRET_STORE_PATH"
    static let runtimeFilePathEnvironmentKey = "HARN_SECRET_FILE_PATH"

    public enum Backend: String, Sendable {
        case system
        case file
        case disabled
    }

    private enum Selection {
        case system
        case file(String)
        case disabled

        var backend: Backend {
            switch self {
            case .system: return .system
            case .file: return .file
            case .disabled: return .disabled
            }
        }
    }

    private static func select(
        environment: [String: String],
        allowsTestOnlyOverrides: Bool,
        systemStoreReachable: () -> Bool
    ) -> Selection {
        if BurinEnvironmentFlag.isEnabled(
            SystemCredentialAccessPolicy.skipEnvironmentKey,
            environment: environment
        ) {
            return .disabled
        }
        let configuredPath = environment[storePathEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitPath = allowsTestOnlyOverrides && configuredPath?.isEmpty == false ? configuredPath : nil
        if let requested = requestedChain(in: environment) {
            let providers = requested.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if !providers.isEmpty, providers.allSatisfy({ $0 == "file" }) {
                return .file(explicitPath ?? userFallbackStorePath())
            }
            // Preserve explicit provider requests and their named failures.
            return .system
        }
        if let explicitPath { return .file(explicitPath) }
        return systemStoreReachable() ? .system : .file(userFallbackStorePath())
    }

    private static func requestedChain(in environment: [String: String]) -> String? {
        guard let raw = environment["HARN_SECRET_PROVIDERS"] else { return nil }
        let requested = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return requested.isEmpty ? nil : requested
    }

    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        servicePrefix: String = HarnSecretProvider.defaultServicePrefix,
        allowsTestOnlyOverrides: Bool = TestOnlyOverridePolicy.isAllowed(),
        systemStoreReachable: @autoclosure () -> Bool = systemStoreIsReachableOnce()
    ) -> any SecretProvider {
        switch select(environment: environment, allowsTestOnlyOverrides: allowsTestOnlyOverrides,
                      systemStoreReachable: systemStoreReachable) {
        case .disabled: return DisabledSecretProvider()
        case .system: return HarnSecretProvider(servicePrefix: servicePrefix)
        case .file(let path): return FileSecretStore(path: path)
        }
    }

    public static func userFallbackStorePath() -> String {
        BurinPlatformPaths.burinFile("harn-secrets.json")
    }

    static func helperBackend(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> HarnProviderCredentialBroker.CredentialHelperBackend {
        switch select(environment: environment, allowsTestOnlyOverrides: TestOnlyOverridePolicy.isAllowed(),
                      systemStoreReachable: systemStoreIsReachableOnce) {
        case .system: return .keyring
        case .file(let path): return .file(path: path)
        case .disabled: return .disabled
        }
    }

    static func runtimeEnvironment(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        allowsTestOnlyOverrides: Bool = TestOnlyOverridePolicy.isAllowed(),
        systemStoreReachable: @autoclosure () -> Bool = systemStoreIsReachableOnce()
    ) -> [String: String] {
        switch select(environment: environment, allowsTestOnlyOverrides: allowsTestOnlyOverrides,
                      systemStoreReachable: systemStoreReachable) {
        case .system:
            return ["HARN_SECRET_PROVIDERS": requestedChain(in: environment) ?? "keyring"]
        case .file(let path):
            return ["HARN_SECRET_PROVIDERS": "file", runtimeFilePathEnvironmentKey: path]
        case .disabled:
            // The bridge strips every secret payload before adding this chain.
            return ["HARN_SECRET_PROVIDERS": "env"]
        }
    }

    /// Ask the canonical native backend, including Secret Service on Linux.
    /// A missing-item delete can succeed even when writes are refused. Require
    /// a synthetic write, exact readback, and cleanup instead. Both the probe
    /// and failure cleanup use the helper's bounded termination path; neither
    /// can leave a detached write racing the fallback decision.
    static func isSystemStoreReachable(probe: (() throws -> Void)? = nil) -> Bool {
        if let probe {
            do {
                try probe()
                return true
            } catch { return false }
        }
        guard !SystemCredentialAccessPolicy.isDisabled() else { return false }
        guard let binary = HarnVMBridge.findHarnBinary(config: HarnVMConfig()) else { return false }
        var environment = ProcessInfo.processInfo.environment
        environment["HARN_SECRET_PROVIDERS"] = "keyring"
        let key = "__burin_store_probe__/\(UUID().uuidString)"
        let result = HarnProviderCredentialBroker.runHarn(
            binaryPath: binary,
            program: HarnProviderCredentialBroker.readinessProgram,
            input: [key: "synthetic-readiness-probe"],
            inheritedEnvironment: environment,
            deadlineSeconds: systemStoreProbeSeconds
        )
        if !result.succeeded {
            // A timeout may interrupt finally after the write. Retry deletion
            // only after the first helper has terminated, and only for our ID.
            _ = HarnProviderCredentialBroker.runHarn(
                binaryPath: binary,
                program: HarnProviderCredentialBroker.deleteProgram,
                input: [key],
                inheritedEnvironment: environment,
                deadlineSeconds: systemStoreProbeSeconds
            )
        }
        return result.succeeded
    }

    static let systemStoreProbeSeconds: Double = 3
    private static let reachabilityMemo = SecretStoreReachabilityMemo()

    public static func systemStoreIsReachableOnce() -> Bool {
        reachabilityMemo.resolve { isSystemStoreReachable() }
    }

    public static func activeBackend(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Backend {
        select(environment: environment, allowsTestOnlyOverrides: TestOnlyOverridePolicy.isAllowed(),
               systemStoreReachable: systemStoreIsReachableOnce).backend
    }

    public static func activeBackendName(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        activeBackend(environment: environment).rawValue
    }

    static func resetReachabilityMemoForTesting() { reachabilityMemo.reset() }
}

/// The bounded probe and publication are one critical section.
final class SecretStoreReachabilityMemo: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool?

    func resolve(_ probe: () -> Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let value { return value }
        let result = probe()
        value = result
        return result
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        value = nil
    }
}

public struct DisabledSecretProvider: SecretProvider {
    public init() {}
    public var providerName: String { "disabled" }
    public var supportsVersions: Bool { false }

    public func get(_ id: HarnSecretID) async throws -> Data {
        throw HarnSecretError.unsupported(provider: providerName, operation: "get")
    }

    public func set(_ id: HarnSecretID, value: Data) async throws {
        throw HarnSecretError.unsupported(provider: providerName, operation: "set")
    }

    public func delete(_ id: HarnSecretID) async throws {
        throw HarnSecretError.unsupported(provider: providerName, operation: "delete")
    }

    public func list(prefix: HarnSecretID) async throws -> [HarnSecretMeta] {
        throw HarnSecretError.unsupported(provider: providerName, operation: "list")
    }
}
