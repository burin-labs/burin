//
//  LLMTypes.swift
//  BurinCore
//
//  Lightweight LLM type definitions used by the agent framework and UI.
//  The actual LLM calls are handled by the Harn VM — these types carry
//  model metadata and provider identity for routing and display.
//  Retained per docs/port-plan/01-llm-providers-audit.md: Swift UI and CLI
//  still need in-process model/provider values while Harn owns LLM execution.
//

import Foundation

// MARK: - Provider Info (replaces LLMProvider protocol)

/// Lightweight carrier for provider name and model ID.
/// The Harn VM handles all actual LLM calls — this struct is only used
/// to pass routing info (environment variables, display strings).
public struct LLMProviderInfo: Sendable {
    public let providerName: String
    public let modelId: String

    /// Provider name matching providers.toml keys (no spaces, lowercase).
    public var harnProviderName: String {
        LLMProviderType(rawValue: providerName)?.harnName
            ?? providerName.lowercased().replacingOccurrences(of: " ", with: "")
    }

    public init(providerName: String, modelId: String) {
        self.providerName = providerName
        self.modelId = modelId
    }
}

// MARK: - Provider Type

public enum LLMProviderType: String, CaseIterable, Codable, Sendable {
    case anthropic = "Anthropic"
    case openai = "OpenAI"
    case huggingface = "Hugging Face"
    case openrouter = "OpenRouter"
    case vercelAIGateway = "Vercel AI Gateway"
    case together = "Together AI"
    case ollama = "Ollama"
    case local = "Local"
    case llamacpp = "llama.cpp"
    case dashscope = "Alibaba DashScope"
    case fireworks = "Fireworks"
    case mlx = "MLX"
    case moonshot = "Moonshot AI"
    case deepinfra = "DeepInfra"
    case sambanova = "SambaNova"
    // Catalog-backed hosted providers previously dropped by the closed enum.
    case baseten = "Baseten"
    case bedrock = "Bedrock"
    case cerebras = "Cerebras"
    case cohere = "Cohere"
    case deepseek = "Deepseek"
    case gemini = "Gemini"
    case groq = "Groq"
    case inception = "Inception"
    case minimax = "Minimax"
    case mistral = "Mistral"
    case nvidia = "Nvidia"
    case vertex = "Vertex"
    case xai = "xAI"
    case zai = "Zai"

    /// Provider name matching providers.toml keys (no spaces, lowercase).
    public var harnName: String {
        switch self {
        case .together: return "together"
        case .llamacpp: return "llamacpp"
        case .dashscope: return "dashscope"
        case .fireworks: return "fireworks"
        case .mlx: return "mlx"
        case .moonshot: return "moonshot"
        case .deepinfra: return "deepinfra"
        case .sambanova: return "sambanova"
        case .vercelAIGateway: return "vercel_ai_gateway"
        case .xai: return "xai"
        default: return rawValue.lowercased().replacingOccurrences(of: " ", with: "")
        }
    }

    /// Build a provider type from a providers.toml key. Inverse of `harnName`.
    public static func fromRegistryName(_ name: String) -> LLMProviderType? {
        let normalized = name.lowercased()
        return allCases.first { $0.harnName == normalized }
    }
}

// MARK: - Model Definition

/// Capabilities a model may support.
///
/// `extendedThinking` and `adaptiveThinking` are mutually exclusive:
/// Anthropic removed the `thinking: {type: "enabled", budget_tokens: N}`
/// surface in Claude Opus 4.7 (returns HTTP 400) and replaced it with
/// `thinking: {type: "adaptive"}`. Claude 4.6 and earlier Opus models
/// keep `extendedThinking`; Opus 4.7+ declares `adaptiveThinking`.
public enum ModelCapability: String, Codable, Hashable, Sendable {
    case tools = "tools"
    case vision = "vision"
    case thinking = "thinking"
    case extendedThinking = "extended_thinking"
    case adaptiveThinking = "adaptive_thinking"
    case streaming = "streaming"
    case promptCaching = "prompt_caching"
}

public struct LLMModel: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let name: String
    /// Catalog-owned compact name for persistent status surfaces. `name`
    /// remains the full resolved identity used by pickers and model details.
    public let displayName: String?
    public let provider: LLMProviderType
    public let capabilities: Set<ModelCapability>
    public let contextWindow: Int
    public let runtimeContextWindow: Int?
    public let streamTimeout: TimeInterval

    public func supports(_ capability: ModelCapability) -> Bool {
        capabilities.contains(capability)
    }

    public var supportsTools: Bool { supports(.tools) }
    public var supportsVision: Bool { supports(.vision) }
    public var supportsThinking: Bool {
        supports(.thinking) || supports(.extendedThinking) || supports(.adaptiveThinking)
    }

    public var effectiveContextWindow: Int {
        runtimeContextWindow ?? contextWindow
    }

    public init(
        id: String,
        name: String,
        displayName: String? = nil,
        provider: LLMProviderType,
        capabilities: Set<ModelCapability>,
        contextWindow: Int? = nil,
        runtimeContextWindow: Int? = nil,
        streamTimeout: TimeInterval? = nil
    ) {
        self.id = id
        self.name = name
        self.displayName = displayName
        self.provider = provider
        self.capabilities = capabilities
        self.contextWindow = contextWindow ?? LLMModel.defaultContextWindow(for: provider)
        self.runtimeContextWindow = runtimeContextWindow
        self.streamTimeout = streamTimeout ?? LLMModel.defaultStreamTimeout(for: provider)
    }

    public init(
        id: String,
        name: String,
        displayName: String? = nil,
        provider: LLMProviderType,
        supportsTools: Bool,
        supportsVision: Bool = false,
        contextWindow: Int? = nil,
        runtimeContextWindow: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.displayName = displayName
        self.provider = provider
        var caps = Set<ModelCapability>()
        if supportsTools { caps.insert(.tools) }
        if supportsVision { caps.insert(.vision) }
        self.capabilities = caps
        self.contextWindow = contextWindow ?? LLMModel.defaultContextWindow(for: provider)
        self.runtimeContextWindow = runtimeContextWindow
        self.streamTimeout = LLMModel.defaultStreamTimeout(for: provider)
    }

    public static func defaultContextWindow(for provider: LLMProviderType) -> Int {
        switch provider {
        case .anthropic: return 200_000
        case .openai: return 128_000
        case .huggingface, .openrouter, .vercelAIGateway, .together, .fireworks: return 131_072
        case .ollama: return 8_000
        case .local: return 32_768
        case .llamacpp: return 131_072
        case .dashscope: return 262_144
        case .mlx: return 262_144
        case .moonshot, .deepinfra, .sambanova: return 131_072
        case .baseten, .bedrock, .cerebras, .cohere, .deepseek, .gemini, .groq,
             .inception, .minimax, .mistral, .nvidia, .vertex, .xai, .zai:
            return 131_072
        }
    }

    public static func defaultStreamTimeout(for provider: LLMProviderType) -> TimeInterval {
        switch provider {
        case .anthropic: return 60
        case .openai: return 60
        case .huggingface, .openrouter, .vercelAIGateway, .together, .fireworks: return 90
        case .ollama: return 300
        case .local: return 300
        case .llamacpp: return 900
        case .dashscope: return 120
        case .mlx: return 900
        case .moonshot, .deepinfra, .sambanova: return 120
        case .baseten, .bedrock, .cerebras, .cohere, .deepseek, .gemini, .groq,
             .inception, .minimax, .mistral, .nvidia, .vertex, .xai, .zai:
            return 90
        }
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(provider)
        hasher.combine(id)
    }

    public static func == (lhs: LLMModel, rhs: LLMModel) -> Bool {
        lhs.provider == rhs.provider && lhs.id == rhs.id
    }
}
