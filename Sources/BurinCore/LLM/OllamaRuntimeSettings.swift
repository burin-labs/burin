import Foundation

// Retained per docs/port-plan/01-llm-providers-audit.md: Harn consumes the
// HARN_OLLAMA_* env vars, while Swift still owns the IDE UserDefaults facade.
public enum OllamaRuntimeSettings {
    public static let numCtxDefaultsKey = "burin_ollamaNumCtx"
    public static let keepAliveDefaultsKey = "burin_ollamaKeepAlive"
    public static let defaultNumCtx = 81_920
    public static let defaultKeepAlive = "30m"

    public static func resolvedBaseURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        inheritedEnvironment: [String: String] = [:]
    ) -> String {
        let configured = [environment["OLLAMA_HOST"], inheritedEnvironment["OLLAMA_HOST"]]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? "http://127.0.0.1:11434"
        return configured.contains("://") ? configured : "http://\(configured)"
    }

    public static let numCtxEnvironmentKeys = [
        "HARN_OLLAMA_NUM_CTX",
        "BURIN_OLLAMA_NUM_CTX",
        "OLLAMA_CONTEXT_LENGTH",
        "OLLAMA_NUM_CTX"
    ]

    public static let keepAliveEnvironmentKeys = [
        "HARN_OLLAMA_KEEP_ALIVE",
        "BURIN_OLLAMA_KEEP_ALIVE",
        "OLLAMA_KEEP_ALIVE"
    ]

    public static func normalizedKeepAliveValue(_ rawValue: String?) -> String {
        let value = (rawValue ?? defaultKeepAlive)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch value {
        case "", "default":
            return defaultKeepAlive
        case "forever", "infinite":
            return "-1"
        default:
            return value
        }
    }

    public static func resolvedNumCtx(
        userDefaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int {
        explicitNumCtx(userDefaults: userDefaults, environment: environment) ?? defaultNumCtx
    }

    public static func explicitNumCtx(
        userDefaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int? {
        for key in numCtxEnvironmentKeys {
            if let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = Int(raw), parsed > 0 {
                return parsed
            }
        }
        let stored = userDefaults.integer(forKey: numCtxDefaultsKey)
        return stored > 0 ? stored : nil
    }

    public static func resolvedKeepAliveValue(
        userDefaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let rawValue = keepAliveEnvironmentKeys.lazy
            .compactMap { environment[$0] }
            .first ?? userDefaults.string(forKey: keepAliveDefaultsKey)
        return normalizedKeepAliveValue(rawValue)
    }

    public static func applyToEnvironment(
        baseEnvironment: [String: String],
        userDefaults: UserDefaults = .standard
    ) -> [String: String] {
        var env = baseEnvironment
        env["OLLAMA_HOST"] = resolvedBaseURL(environment: env)

        let keepAlive = resolvedKeepAliveValue(userDefaults: userDefaults, environment: env)
        env["OLLAMA_KEEP_ALIVE"] = keepAlive
        // Harn v0.7.35+ reads HARN_OLLAMA_*; older builds read BURIN_OLLAMA_*.
        // Set both so the bundled runtime picks up the tuning either way.
        if env["HARN_OLLAMA_KEEP_ALIVE"] == nil {
            env["HARN_OLLAMA_KEEP_ALIVE"] = keepAlive
        }
        if env["BURIN_OLLAMA_KEEP_ALIVE"] == nil {
            env["BURIN_OLLAMA_KEEP_ALIVE"] = keepAlive
        }

        let numCtx = String(resolvedNumCtx(userDefaults: userDefaults, environment: env))
        env["OLLAMA_CONTEXT_LENGTH"] = numCtx
        if env["HARN_OLLAMA_NUM_CTX"] == nil {
            env["HARN_OLLAMA_NUM_CTX"] = numCtx
        }
        if env["BURIN_OLLAMA_NUM_CTX"] == nil {
            env["BURIN_OLLAMA_NUM_CTX"] = numCtx
        }

        return env
    }
}
