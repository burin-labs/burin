//
//  LLMProvider+Credentials.swift
//  BurinApp
//

import BurinCore

extension LLMProviderType {
    var credentialAccount: String {
        switch self {
        case .anthropic:
            return "anthropic"
        case .openai:
            return "openai"
        case .openrouter:
            return "openrouter"
        case .vercelAIGateway:
            return "vercel_ai_gateway"
        case .huggingface:
            return "huggingface"
        default:
            return harnName
        }
    }
}
