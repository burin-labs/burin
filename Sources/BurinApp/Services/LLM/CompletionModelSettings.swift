//
//  CompletionModelSettings.swift
//  burin
//
//  Dedicated model route for inline editor completions. This intentionally
//  stays separate from ModelRegistry's planner/agent selection.
//

import Foundation
import BurinCore

enum CompletionModelSettings {
    static let modelDefaultsKey = "burin_completionModel"
    static let providerDefaultsKey = "burin_completionProvider"
    static let disabledLanguagesDefaultsKey = "burin_completionDisabledLanguages"

    static let modelEnvKey = "BURIN_COMPLETION_MODEL"
    static let providerEnvKey = "BURIN_COMPLETION_PROVIDER"

    static let defaultModel = "qwen2.5-coder:1.5b"
    static let defaultProvider = LLMProviderType.ollama
    static let latencyBudgetMs = 200

    static func modelID(defaults: UserDefaults = .standard) -> String {
        nonEmpty(ProcessInfo.processInfo.environment[modelEnvKey])
            ?? nonEmpty(defaults.string(forKey: modelDefaultsKey))
            ?? defaultModel
    }

    static func provider(defaults: UserDefaults = .standard) -> LLMProviderType {
        let raw = nonEmpty(ProcessInfo.processInfo.environment[providerEnvKey])
            ?? nonEmpty(defaults.string(forKey: providerDefaultsKey))
        return raw.flatMap(providerType(from:)) ?? defaultProvider
    }

    static func route(defaults: UserDefaults = .standard) -> CompletionModelRoute {
        CompletionModelRoute(provider: provider(defaults: defaults), modelID: modelID(defaults: defaults))
    }

    static func disabledLanguages(defaults: UserDefaults = .standard) -> Set<String> {
        parseLanguageList(defaults.string(forKey: disabledLanguagesDefaultsKey))
    }

    static func disabledLanguagesText(defaults: UserDefaults = .standard) -> String {
        disabledLanguages(defaults: defaults).sorted().joined(separator: ", ")
    }

    static func saveDisabledLanguagesText(_ value: String, defaults: UserDefaults = .standard) {
        defaults.set(parseLanguageList(value).sorted().joined(separator: ","), forKey: disabledLanguagesDefaultsKey)
    }

    static func isEnabled(for language: String, defaults: UserDefaults = .standard) -> Bool {
        !disabledLanguages(defaults: defaults).contains(normalizeLanguage(language))
    }

    @MainActor
    static func isRouteAvailable(_ route: CompletionModelRoute, defaults: UserDefaults = .standard) -> Bool {
        switch route.provider {
        case .ollama, .llamacpp, .local, .mlx:
            return true
        case .anthropic:
            return SecretsManager.shared.hasAnthropicKey
        case .openai:
            return SecretsManager.shared.hasOpenAIKey
        case .huggingface:
            return SecretsManager.shared.hasHuggingFaceKey
        case .openrouter:
            return SecretsManager.shared.hasOpenRouterKey
        case .vercelAIGateway:
            return SecretsManager.shared.hasVercelAIGatewayKey
        case .together:
            return SecretsManager.shared.hasTogetherAIKey
        case .dashscope:
            return SecretsManager.shared.hasDashScopeKey
        case .fireworks:
            return SecretsManager.shared.hasFireworksKey
        case .moonshot:
            return SecretsManager.shared.hasMoonshotKey
        case .deepinfra:
            return SecretsManager.shared.hasDeepInfraKey
        case .sambanova:
            return SecretsManager.shared.hasSambaNovaKey
        case .baseten, .bedrock, .cerebras, .cohere, .deepseek, .gemini, .groq,
             .inception, .minimax, .mistral, .nvidia, .vertex, .xai, .zai:
            return ModelProviderStatus.hasCatalogCredential(for: route.provider)
        }
    }

    @MainActor
    static func harnEnvironment(for route: CompletionModelRoute) async -> [String: String] {
        var env = await HarnLLMEnvironment.build(providerName: route.provider.harnName)
        env["HARN_LLM_PROVIDER"] = route.provider.harnName
        env["HARN_LLM_MODEL"] = route.modelID
        env[modelEnvKey] = route.modelID
        env[providerEnvKey] = route.provider.harnName
        return env
    }

    static func normalizeLanguage(_ language: String) -> String {
        language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func parseLanguageList(_ raw: String?) -> Set<String> {
        let separators = CharacterSet(charactersIn: ", \n\t")
        let values = (raw ?? "")
            .components(separatedBy: separators)
            .map(normalizeLanguage)
            .filter { !$0.isEmpty }
        return Set(values)
    }

    private static func providerType(from raw: String) -> LLMProviderType? {
        if let provider = LLMProviderType(rawValue: raw) {
            return provider
        }
        return LLMProviderType.fromRegistryName(raw)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        value.trimmedNonEmpty
    }
}

struct CompletionModelRoute: Equatable, Sendable {
    let provider: LLMProviderType
    let modelID: String

    var providerName: String {
        provider.harnName
    }
}
