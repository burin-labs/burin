//
//  ProviderHealthcheck.swift
//  BurinCore
//
//  Validates API keys against healthcheck probes declared in Harn's provider
//  catalog. Burin keeps only the host-facing wrapper API for Settings.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Result of an API key healthcheck.
public struct HealthcheckResult: Sendable {
    public let provider: String
    public let valid: Bool
    public let message: String
    /// Provider-specific metadata (e.g. usage, account name, tier).
    public let metadata: [String: String]

    public init(provider: String, valid: Bool, message: String, metadata: [String: String] = [:]) {
        self.provider = provider
        self.valid = valid
        self.message = message
        self.metadata = metadata
    }
}

/// Validates API keys against provider healthcheck endpoints.
/// All checks are expected to be free — no tokens consumed.
public enum ProviderHealthcheck {

    struct BuiltHealthcheckRequest {
        let provider: ProviderRegistry.Provider
        let request: URLRequest
    }

    enum HealthcheckRequestBuildResult {
        case success(BuiltHealthcheckRequest)
        case failure(HealthcheckResult)
    }

    public static func checkOpenRouter(apiKey: String) async -> HealthcheckResult {
        await checkProvider("openrouter", apiKey: apiKey)
    }

    public static func checkVercelAIGateway(apiKey: String) async -> HealthcheckResult {
        await checkProvider("vercel_ai_gateway", apiKey: apiKey)
    }

    public static func checkAnthropic(apiKey: String) async -> HealthcheckResult {
        await checkProvider("anthropic", apiKey: apiKey)
    }

    public static func checkOpenAI(apiKey: String) async -> HealthcheckResult {
        await checkProvider("openai", apiKey: apiKey)
    }

    public static func checkHuggingFace(apiKey: String) async -> HealthcheckResult {
        await checkProvider("huggingface", apiKey: apiKey)
    }

    public static func checkTogetherAI(apiKey: String) async -> HealthcheckResult {
        await checkProvider("together", apiKey: apiKey)
    }

    public static func checkProvider(
        _ providerName: String,
        apiKey: String,
        registry: ProviderRegistry = .shared,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> HealthcheckResult {
        switch makeHealthcheckRequest(
            providerName: providerName,
            apiKey: apiKey,
            registry: registry,
            environment: environment
        ) {
        case .success(let built):
            return await execute(built)
        case .failure(let result):
            return result
        }
    }

    static func makeHealthcheckRequest(
        providerName: String,
        apiKey: String,
        registry: ProviderRegistry = .shared,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> HealthcheckRequestBuildResult {
        guard let provider = registry.provider(named: providerName) else {
            return .failure(HealthcheckResult(provider: providerName, valid: false, message: "Unknown provider"))
        }
        guard let healthcheck = provider.healthcheck else {
            return .failure(
                HealthcheckResult(
                    provider: provider.displayName,
                    valid: false,
                    message: "No catalog healthcheck configured"
                )
            )
        }
        guard let url = healthcheckURL(for: provider, healthcheck: healthcheck, environment: environment) else {
            return .failure(
                HealthcheckResult(provider: provider.displayName, valid: false, message: "Invalid healthcheck URL")
            )
        }

        var request = URLRequest(url: url)
        request.httpMethod = healthcheck.method.uppercased()
        request.timeoutInterval = 10
        for (key, value) in provider.extraHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let authError = applyAuth(provider: provider, apiKey: apiKey, request: &request) {
            return .failure(authError)
        }
        if let body = healthcheck.body {
            request.httpBody = Data(body.utf8)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
        }
        return .success(BuiltHealthcheckRequest(provider: provider, request: request))
    }

    private static func execute(_ built: BuiltHealthcheckRequest) async -> HealthcheckResult {
        do {
            let (data, response) = try await URLSession.shared.data(for: built.request)
            guard let http = response as? HTTPURLResponse else {
                return HealthcheckResult(provider: built.provider.displayName, valid: false, message: "Invalid response")
            }
            if (200..<300).contains(http.statusCode) {
                return HealthcheckResult(
                    provider: built.provider.displayName,
                    valid: true,
                    message: "Key valid",
                    metadata: [
                        "status": String(http.statusCode),
                        "method": built.request.httpMethod ?? "GET",
                        "url": built.request.url?.absoluteString ?? ""
                    ]
                )
            }
            return HealthcheckResult(
                provider: built.provider.displayName,
                valid: false,
                message: http.statusCode == 401
                    ? "Invalid API key"
                    : "HTTP \(http.statusCode): \(bodySnippet(data))"
            )
        } catch {
            return HealthcheckResult(
                provider: built.provider.displayName,
                valid: false,
                message: "Connection error: \(error.localizedDescription)"
            )
        }
    }

    private static func applyAuth(
        provider: ProviderRegistry.Provider,
        apiKey: String,
        request: inout URLRequest
    ) -> HealthcheckResult? {
        switch provider.authStyle?.lowercased() ?? "none" {
        case "none":
            return nil
        case "bearer":
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            return nil
        case "header":
            guard let header = provider.authHeader, !header.isEmpty else {
                return HealthcheckResult(
                    provider: provider.displayName,
                    valid: false,
                    message: "Catalog provider is missing auth header metadata"
                )
            }
            request.setValue(apiKey, forHTTPHeaderField: header)
            return nil
        default:
            return HealthcheckResult(
                provider: provider.displayName,
                valid: false,
                message: "Unsupported catalog auth style: \(provider.authStyle ?? "unknown")"
            )
        }
    }

    private static func healthcheckURL(
        for provider: ProviderRegistry.Provider,
        healthcheck: ProviderRegistry.Healthcheck,
        environment: [String: String]
    ) -> URL? {
        if let absolute = healthcheck.url {
            return URL(string: absolute)
        }
        guard let path = healthcheck.path,
              let baseURL = providerBaseURL(provider, environment: environment) else {
            return nil
        }
        return URL(string: joinURL(baseURL, path))
    }

    private static func providerBaseURL(
        _ provider: ProviderRegistry.Provider,
        environment: [String: String]
    ) -> String? {
        provider.resolvedBaseURL(environment: environment)
    }

    private static func joinURL(_ baseURL: String, _ path: String) -> String {
        "\(baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")))/\(path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))"
    }

    private static func bodySnippet(_ data: Data) -> String {
        String(data: data, encoding: .utf8).map { String($0.prefix(200)) } ?? ""
    }
}
