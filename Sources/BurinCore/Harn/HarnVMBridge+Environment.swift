//
//  HarnVMBridge+Environment.swift
//  BurinCore
//
//  Canonical process environment and runtime-root projection for Harn.
//

import Foundation

extension HarnVMBridge {
    /// Harn's host-owned provider overlay, below user-global provider config.
    public static let hostProvidersConfigEnvironmentKey = "HARN_HOST_PROVIDERS_CONFIG"

    private static let harnSecretEnvironmentControls: Set<String> = [
        "HARN_SECRET_NAMESPACE",
        "HARN_SECRET_PROVIDERS"
    ]

    private static let bundledProviderAuthEnvironmentKeys =
        ProviderRegistry.bundledCatalogRegistry().providers().reduce(into: Set<String>()) { keys, provider in
            keys.formUnion(provider.authEnvKeys)
        }

    /// The generated catalog owns provider authentication names. Preserve
    /// bundled names when a runtime catalog refresh reports a smaller set.
    static var providerAuthEnvironmentKeys: Set<String> {
        ProviderRegistry.shared.providers().reduce(into: bundledProviderAuthEnvironmentKeys) { keys, provider in
            keys.formUnion(provider.authEnvKeys)
        }
    }

    private static let bundledProviderCredentialEnvironmentKeys =
        ProviderRegistry.bundledCatalogRegistry().providers().reduce(into: Set<String>()) { keys, provider in
            keys.formUnion(provider.credentialEnvironmentKeys)
        }

    /// API-key and independent SDK inputs are private to Harn's process.
    /// SDK inputs remain native inputs, rather than opaque API-key references.
    static var providerCredentialEnvironmentKeys: Set<String> {
        ProviderRegistry.shared.providers().reduce(into: bundledProviderCredentialEnvironmentKeys) { keys, provider in
            keys.formUnion(provider.credentialEnvironmentKeys)
        }
    }

    /// Path to Burin's bundled provider overlay for Harn VM config.
    public static var providersConfigPath: String? {
        BurinCoreResources.bundle.url(forResource: "providers", withExtension: "toml")?.path
    }

    /// Only route facts needed by Harn's policy preview. This path never
    /// resolves credentials, populates secret stores, or starts telemetry.
    public static func inferenceAdmissionEnvironment(
        extra: [String: String], privacy: PrivacyProfile,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var keys: Set<String> = [
            "HOME", "XDG_CONFIG_HOME", "APPDATA", "PATH", "TMPDIR", "TEMP", "TMP",
            hostProvidersConfigEnvironmentKey, "HARN_PROVIDERS_CONFIG"
        ]
        for provider in ProviderRegistry.shared.providers() {
            if let key = provider.baseURLEnvKey { keys.insert(key) }
            if let key = provider.regionEnvKey { keys.insert(key) }
        }
        keys.subtract(providerAuthEnvironmentKeys)
        let routing = resolvedOllamaRuntimeEnvironment(baseEnvironment: baseEnvironment)
        var environment = routing.filter { keys.contains($0.key) }
        for (key, value) in extra where keys.contains(key) {
            environment[key] = value
        }
        if environment[hostProvidersConfigEnvironmentKey] == nil {
            environment[hostProvidersConfigEnvironmentKey] = providersConfigPath
        }
        environment[PrivacyProfile.hostBoundaryEnvironmentKey] = privacy.hostBoundaryJSON
        environment["LANG"] = "en_US.UTF-8"
        environment["TERM"] = "dumb"
        return normalizedProviderConfigurationPaths(environment)
    }

    /// Resolve explicit config paths once, before a child changes directory.
    /// Both preview and execution then read the same provider overlays.
    static func normalizedProviderConfigurationPaths(
        _ environment: [String: String],
        relativeTo directory: String = FileManager.default.currentDirectoryPath
    ) -> [String: String] {
        var resolved = environment
        let base = URL(fileURLWithPath: directory, isDirectory: true)
        for key in [hostProvidersConfigEnvironmentKey, "HARN_PROVIDERS_CONFIG"] {
            guard let path = environment[key], !path.isEmpty else { continue }
            resolved[key] = URL(fileURLWithPath: path, relativeTo: base).standardizedFileURL.path
        }
        return resolved
    }

    /// Build the environment dict every Harn child process should inherit.
    /// Catalog-declared provider credentials are removed from the ambient
    /// process environment first; callers may admit only projected
    /// `harn-secret://` references through `extra`. Layers in: the locale
    /// + dumb-TTY signals, `HARN_HOST_PROVIDERS_CONFIG` pointing at Burin's
    /// bundled provider overlay below `HARN_PROVIDERS_CONFIG` or the user's
    /// home file, the OTLP exporter env vars when the user has opted into local
    /// telemetry, and the Ollama runtime overrides applied last so they win.
    /// Raw model launches use the same saved ceiling as ACP turns.
    public static func harnModelProcessEnvironment(
        extra: [String: String],
        privacyProfilePath: String = PrivacyProfile.configPath()
    ) throws -> [String: String] {
        harnModelProcessEnvironment(
            extra: extra,
            privacyProfile: try PrivacyProfile.loadValidated(path: privacyProfilePath)
        )
    }

    /// Project an already admitted saved boundary without reading it again.
    public static func harnModelProcessEnvironment(
        extra: [String: String],
        privacyProfile: PrivacyProfile
    ) -> [String: String] {
        var environment = harnProcessEnvironment(extra: extra)
        environment[PrivacyProfile.hostBoundaryEnvironmentKey] = privacyProfile.hostBoundaryJSON
        return environment
    }

    static func harnProcessEnvironment(
        extra: [String: String],
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env = baseEnvironment.filter {
            !isHarnSecretPayloadEnvironmentKey($0.key)
        }
        let providerAuthKeys = providerAuthEnvironmentKeys
        for key in providerAuthKeys {
            env.removeValue(forKey: key)
        }
        for (key, value) in extra where !isHarnSecretPayloadEnvironmentKey(key) {
            if providerAuthKeys.contains(key),
               !value.hasPrefix(HarnProviderCredentialBroker.referencePrefix) {
                continue
            }
            env[key] = value
        }
        for (key, value) in HarnSecretStoreResolver.runtimeEnvironment(environment: env) {
            env[key] = value
        }
        // Transfer only values this host granted for references in this launch.
        // Explicit durable chains continue to resolve through their stores.
        let payload = HarnSessionSecretMemory.shared.payloadEnvironment(forReferencesIn: extra)
        let requestedChain = baseEnvironment.merging(extra) { _, new in new }["HARN_SECRET_PROVIDERS"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        for (key, value) in HarnSessionSecretMemory.runtimeHandoff(
            payload: payload, requestedChain: requestedChain,
            runtimeChain: env["HARN_SECRET_PROVIDERS"] ?? ""
        ) {
            env[key] = value
        }
        env["HARN_SECRET_NAMESPACE"] = HarnProviderCredentialBroker.secretNamespace
        if SystemCredentialAccessPolicy.isDisabled() {
            // Preserve the parent test process's hermetic credential boundary
            // when it launches a child named `harn` or `burin`.
            env[SystemCredentialAccessPolicy.skipEnvironmentKey] = "1"
        }
        env["TERM"] = "dumb"
        env["LANG"] = "en_US.UTF-8"
        if env[hostProvidersConfigEnvironmentKey] == nil,
           let bundledProviders = providersConfigPath {
            env[hostProvidersConfigEnvironmentKey] = bundledProviders
        }
        env = BurinOTelSettings.applyToEnvironment(baseEnvironment: env)
        env = resolvedOllamaRuntimeEnvironment(baseEnvironment: env)
        // Quiet by default: suppress Harn event-sink info while preserving
        // warnings/errors. Verbose opt-in and explicit HARN_LOG_LEVEL win.
        return withDefaultHarnLogLevel(normalizedProviderConfigurationPaths(env))
    }

    private static func isHarnSecretPayloadEnvironmentKey(_ key: String) -> Bool {
        key.hasPrefix("HARN_SECRET_") && !harnSecretEnvironmentControls.contains(key)
    }

    static func resolvedOllamaRuntimeEnvironment(
        baseEnvironment: [String: String],
        userDefaults: UserDefaults = .standard
    ) -> [String: String] {
        OllamaRuntimeSettings.applyToEnvironment(
            baseEnvironment: baseEnvironment,
            userDefaults: userDefaults
        )
    }

}
