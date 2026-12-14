//
//  ModelProviderStatus.swift
//  burin
//
//  Single source of truth for "is this provider usable right now" and for
//  the model-picker menu-item chrome. Shared by the chat-panel picker
//  (`LLMPanelView`) and the agent-header picker (`AgentModeView`) so both
//  surfaces agree on configured/not-configured state and render the same
//  SF-Symbol lock/checkmark treatment instead of drifting (the header used
//  a bare checkmark with no not-configured cue; the panel used emoji).
//

import SwiftUI
import BurinCore

// `SecretsManager.shared` is main-actor isolated, and both callers (the
// chat-panel and agent-header pickers) run on the main actor, so scope the
// whole helper to `@MainActor` rather than hopping actors per property.
@MainActor
enum ModelProviderStatus {
    /// Whether any hosted provider has a direct credential: one of the facts
    /// the shared first-run contract uses to decide whether to ask where model
    /// requests may run.
    /// Which providers are hosted and which names unlock each comes from the
    /// host core, so a credential-chain-only provider such as Bedrock counts.
    static var hasHostedCredential: Bool {
        let process = ProcessInfo.processInfo.environment
        let dotenv = SecretsManager.shared.loadedDotEnv()
        return ProviderRegistry.shared.hostedCredentialSets().contains { provider, names in
            if names.contains(where: { !(process[$0] ?? "").isEmpty || !(dotenv[$0] ?? "").isEmpty }) {
                return true
            }
            let account = LLMProviderType.allCases.first { $0.harnName == provider }?.credentialAccount ?? provider
            return !(BurinCredentialClient.shared.cachedValue(for: account) ?? "").isEmpty
        }
    }

    /// Whether `provider` has the credentials / local backend it needs to be
    /// selected via direct supply. Reads the shared secrets store plus the
    /// persisted local backend probes so callers without their own probe state
    /// still agree.
    static func isConfigured(_ provider: LLMProviderType) -> Bool {
        if let legacy = legacyConfigured(provider) {
            return legacy
        }
        return hasCatalogCredential(for: provider)
    }

    private static func legacyConfigured(_ provider: LLMProviderType) -> Bool? {
        switch provider {
        case .ollama:
            return UserDefaults.standard.bool(forKey: "burin_ollamaAvailable")
        case .local:
            return LocalLLMSettings.isConfigured()
        case .llamacpp:
            return UserDefaults.standard.bool(forKey: "burin_llamacppAvailable")
        case .mlx:
            return true
        case .anthropic, .openai, .huggingface, .openrouter, .vercelAIGateway, .together,
             .dashscope, .fireworks, .moonshot, .deepinfra, .sambanova:
            return legacySecretConfigured(provider)
        case .baseten, .bedrock, .cerebras, .cohere, .deepseek, .gemini, .groq,
             .inception, .minimax, .mistral, .nvidia, .vertex, .xai, .zai:
            return nil
        }
    }

    private static func legacySecretConfigured(_ provider: LLMProviderType) -> Bool {
        let secrets = SecretsManager.shared
        switch provider {
        case .anthropic: return secrets.hasAnthropicKey
        case .openai: return secrets.hasOpenAIKey
        case .huggingface: return secrets.hasHuggingFaceKey
        case .openrouter: return secrets.hasOpenRouterKey
        case .vercelAIGateway: return secrets.hasVercelAIGatewayKey
        case .together: return secrets.hasTogetherAIKey
        case .dashscope: return secrets.hasDashScopeKey
        case .fireworks: return secrets.hasFireworksKey
        case .moonshot: return secrets.hasMoonshotKey
        case .deepinfra: return secrets.hasDeepInfraKey
        case .sambanova: return secrets.hasSambaNovaKey
        default:
            return false
        }
    }

    /// Direct key or runtime usability for picker selection.
    static func isUsable(_ provider: LLMProviderType) -> Bool {
        ModelPickerAvailability.isUsable(provider: provider, isDirectlyConfigured: isConfigured(provider))
    }

    /// Tooltip explaining why a menu row is or is not selectable.
    static func helpText(model: LLMModel, configured: Bool, providerMatches: Bool) -> String {
        if !providerMatches {
            return SettingsL10n.Model.switchProviderToUse(model.provider.rawValue)
        }
        if configured {
            return model.id
        }
        if model.provider == .local {
            return L10n.LLMPanelExt.configureLocalServer
        }
        return L10n.LLMPanelExt.providerNotConfigured
    }

    /// Catalog-owned auth env keys plus the durable credential store. Used for
    /// newly typed hosted providers that do not yet have dedicated
    /// SecretsManager published properties.
    static func hasCatalogCredential(for provider: LLMProviderType) -> Bool {
        let envKeys = ProviderRegistry.shared.provider(named: provider.harnName)?.authEnvKeys ?? []
        let process = ProcessInfo.processInfo.environment
        for key in envKeys {
            if let value = process[key], !value.isEmpty {
                return true
            }
        }
        let dotenv = SecretsManager.shared.loadedDotEnv()
        for key in envKeys {
            if let value = dotenv[key], !value.isEmpty {
                return true
            }
        }
        if let cached = BurinCredentialClient.shared.cachedValue(for: provider.credentialAccount),
           !cached.isEmpty {
            return true
        }
        return false
    }
}
