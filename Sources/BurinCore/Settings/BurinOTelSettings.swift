//
//  BurinOTelSettings.swift
//  BurinCore
//
//  User-controlled local OpenTelemetry export for long-running agent
//  sessions. Endpoint + service name flow through to every spawned
//  Harn child via `HarnVMBridge.harnProcessEnvironment`, which lets
//  the bundled Harn runtime activate its own `OtelSink` against the
//  configured collector.
//
//  Disabled by default — observability is explicit opt-in.
//

import Foundation

/// Settings facade for the bundled Harn runtime's OTLP exporter. The
/// Harn-side wiring (`harn-vm::events::install_otel_sink_from_env`)
/// reads `HARN_OTEL_ENDPOINT` and `HARN_OTEL_SERVICE_NAME` at process
/// start; this helper writes those env vars whenever the user has
/// enabled local OTel export.
///
/// All accessors fall back to env-var overrides first so CI and ad-hoc
/// shell invocations can opt in without touching UserDefaults.
public enum BurinOTelSettings {
    public static let enabledDefaultsKey = "burin_otelEnabled"
    public static let endpointDefaultsKey = "burin_otelEndpoint"
    public static let serviceNameDefaultsKey = "burin_otelServiceName"

    /// Default service name Burin attaches to OTLP exports so a single
    /// honeycomb/datadog/langfuse view can filter on `burin-code`
    /// without per-host configuration.
    public static let defaultServiceName = "burin-code"

    /// Env var the user can set to force-enable OTel without touching
    /// the UI (useful for CI debug captures). Any non-empty value
    /// treated as truthy.
    public static let enabledEnvKey = "BURIN_OTEL_ENABLED"

    /// Harn-side env var name the spawned Harn child reads to discover
    /// the collector. Mirrors the env-var contract documented in
    /// `harn-vm::events::install_otel_sink_from_env`.
    public static let endpointHarnEnvKey = "HARN_OTEL_ENDPOINT"
    public static let serviceNameHarnEnvKey = "HARN_OTEL_SERVICE_NAME"

    /// Burin-prefixed override read from the host process env. Lets
    /// the user set `BURIN_OTEL_ENDPOINT=...` and have it flow to the
    /// Harn child without going through settings.
    public static let endpointEnvKey = "BURIN_OTEL_ENDPOINT"
    public static let serviceNameEnvKey = "BURIN_OTEL_SERVICE_NAME"

    /// Whether the user has opted into local OTel export. Honors env
    /// override → UserDefaults → `false`.
    public static func isEnabled(
        userDefaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if let raw = environment[enabledEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return parseTruthy(raw)
        }
        return userDefaults.bool(forKey: enabledDefaultsKey)
    }

    /// Resolved endpoint after layering env override → UserDefaults.
    /// Returns nil when the user has not configured an endpoint; the
    /// caller must treat nil + `isEnabled == true` as a misconfigured
    /// state and skip injection (env-var-driven Harn auto-detection
    /// stays off when no endpoint is set).
    public static func endpoint(
        userDefaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        if let raw = environment[endpointEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return raw
        }
        let stored = userDefaults
            .string(forKey: endpointDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stored?.isEmpty == false ? stored : nil
    }

    /// Resolved service name. Defaults to `burin-code` when nothing
    /// is configured so the operator sees a consistent identifier in
    /// the collector even before they customise it per-deployment.
    public static func serviceName(
        userDefaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let raw = environment[serviceNameEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return raw
        }
        if let stored = userDefaults
            .string(forKey: serviceNameDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !stored.isEmpty {
            return stored
        }
        return defaultServiceName
    }

    /// Persist the user's choice. Empty endpoint clears the override
    /// rather than storing a sentinel so a future reset reverts to
    /// "unconfigured" cleanly.
    public static func save(
        enabled: Bool,
        endpoint: String?,
        serviceName: String?,
        userDefaults: UserDefaults = .standard
    ) {
        userDefaults.set(enabled, forKey: enabledDefaultsKey)
        let trimmedEndpoint = endpoint?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedEndpoint, !trimmedEndpoint.isEmpty {
            userDefaults.set(trimmedEndpoint, forKey: endpointDefaultsKey)
        } else {
            userDefaults.removeObject(forKey: endpointDefaultsKey)
        }
        let trimmedService = serviceName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedService, !trimmedService.isEmpty, trimmedService != defaultServiceName {
            userDefaults.set(trimmedService, forKey: serviceNameDefaultsKey)
        } else {
            userDefaults.removeObject(forKey: serviceNameDefaultsKey)
        }
    }

    /// Apply the configured OTel env vars to a Harn child's
    /// environment dict. Skips entirely when disabled OR when no
    /// endpoint is configured (a half-configured state must not
    /// silently activate the exporter). Pre-existing values in the
    /// child env always win — both the operator's shell export and a
    /// caller that wants to override per-invocation can still take
    /// precedence.
    public static func applyToEnvironment(
        baseEnvironment: [String: String],
        userDefaults: UserDefaults = .standard,
        hostEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env = baseEnvironment
        guard isEnabled(userDefaults: userDefaults, environment: hostEnvironment) else {
            return env
        }
        guard let configuredEndpoint = endpoint(
            userDefaults: userDefaults,
            environment: hostEnvironment
        ) else {
            return env
        }
        if env[endpointHarnEnvKey] == nil {
            env[endpointHarnEnvKey] = configuredEndpoint
        }
        let configuredService = serviceName(
            userDefaults: userDefaults,
            environment: hostEnvironment
        )
        if env[serviceNameHarnEnvKey] == nil {
            env[serviceNameHarnEnvKey] = configuredService
        }
        return env
    }

    /// Truthy-value parser matching the conventions of other Burin
    /// boolean env vars (e.g. `BURIN_CACHE_DISABLE`).
    private static func parseTruthy(_ raw: String) -> Bool {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on": return true
        default: return false
        }
    }
}
