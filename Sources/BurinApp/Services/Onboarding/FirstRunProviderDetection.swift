//
//  FirstRunProviderDetection.swift
//  BurinApp
//
//  Local/provider setup probes for the first-run wizard.
//

import Foundation
import BurinCore

struct FirstRunProviderDetection: Identifiable, Equatable {
    enum Source: String, Codable {
        case ollama
        case lmStudio
        case environment
        case manual
    }

    let source: Source
    let provider: LLMProviderType
    let title: String
    let detail: String
    let envKey: String?
    let baseURL: String?
    let modelID: String?
    let requiresRemoteConsent: Bool
    /// Every model the local server reported, in its own order. `nil` means
    /// the list could not be read, which is not a measured empty runtime.
    var installedModelIDs: [String]?

    var id: String {
        [
            source.rawValue,
            provider.harnName,
            envKey ?? "",
            baseURL ?? "",
            modelID ?? ""
        ].joined(separator: ":")
    }

    var isLocal: Bool {
        !requiresRemoteConsent
    }
}

protocol FirstRunHTTPClient: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

extension URLSession: FirstRunHTTPClient {}

struct FirstRunProviderDetector: Sendable {
    var environment: [String: String]
    var httpClient: FirstRunHTTPClient

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        httpClient: FirstRunHTTPClient = URLSession.shared
    ) {
        self.environment = environment
        self.httpClient = httpClient
    }

    func detect() async -> [FirstRunProviderDetection] {
        async let ollama = detectOllama()
        async let lmStudio = detectLMStudio()

        var detections = environmentDetections()
        detections.append(contentsOf: await ollama)
        detections.append(contentsOf: await lmStudio)

        return detections.uniquedByID()
            .sorted { lhs, rhs in
                sortKey(lhs) < sortKey(rhs)
            }
    }

    /// Providers first run offers when their key is already in the
    /// environment. This tracks Harn's curated short list — the providers its
    /// missing-credentials error names — so someone who set one of those keys
    /// on Harn's advice is met by a wizard that recognises it.
    private func environmentDetections() -> [FirstRunProviderDetection] {
        [
            envDetection(envKey: "ANTHROPIC_API_KEY", provider: .anthropic, title: "Anthropic key"),
            envDetection(envKey: "OPENAI_API_KEY", provider: .openai, title: "OpenAI key"),
            envDetection(envKey: "OPENROUTER_API_KEY", provider: .openrouter, title: "OpenRouter key"),
            envDetection(
                envKeys: ["GEMINI_API_KEY", "GOOGLE_API_KEY"],
                provider: .gemini,
                title: "Google Gemini key"
            ),
            envDetection(envKey: "GROQ_API_KEY", provider: .groq, title: "Groq key"),
            envDetection(envKey: "DEEPSEEK_API_KEY", provider: .deepseek, title: "DeepSeek key"),
            envDetection(
                envKeys: ["AI_GATEWAY_API_KEY", "VERCEL_AI_GATEWAY_API_KEY"],
                provider: .vercelAIGateway,
                title: "Vercel AI Gateway key"
            )
        ].compactMap { $0 }
    }

    private func envDetection(
        envKeys: [String],
        provider: LLMProviderType,
        title: String
    ) -> FirstRunProviderDetection? {
        for envKey in envKeys {
            if let detection = envDetection(envKey: envKey, provider: provider, title: title) {
                return detection
            }
        }
        return nil
    }

    private func envDetection(
        envKey: String,
        provider: LLMProviderType,
        title: String
    ) -> FirstRunProviderDetection? {
        guard let value = environment[envKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return FirstRunProviderDetection(
            source: .environment,
            provider: provider,
            title: title,
            detail: "\(envKey) is available in this launch environment.",
            envKey: envKey,
            baseURL: nil,
            modelID: nil,
            requiresRemoteConsent: true
        )
    }

    private func detectOllama() async -> [FirstRunProviderDetection] {
        guard let url = URL(string: "http://127.0.0.1:11434/api/tags") else { return [] }
        do {
            let (data, response) = try await httpData(url: url)
            guard response.statusCode == 200 else { return [] }
            let installed = OllamaPreflight.installedModelNames(fromTags: data)
            let modelNames = installed ?? []
            let modelSummary = modelSummary(modelNames)
            return [
                FirstRunProviderDetection(
                    source: .ollama,
                    provider: .ollama,
                    title: "Ollama",
                    detail: "Local Ollama server is reachable\(modelSummary).",
                    envKey: nil,
                    baseURL: "http://127.0.0.1:11434",
                    modelID: modelNames.first,
                    requiresRemoteConsent: false,
                    installedModelIDs: installed
                )
            ]
        } catch {
            return []
        }
    }

    private func detectLMStudio() async -> [FirstRunProviderDetection] {
        guard let url = URL(string: "http://127.0.0.1:1234/v1/models") else { return [] }
        do {
            let (data, response) = try await httpData(url: url)
            guard response.statusCode == 200 else { return [] }
            let modelNames = modelNamesFromOpenAIModels(data)
            let modelSummary = modelSummary(modelNames)
            return [
                FirstRunProviderDetection(
                    source: .lmStudio,
                    provider: .local,
                    title: "LM Studio",
                    detail: "OpenAI-compatible local server is reachable\(modelSummary).",
                    envKey: nil,
                    baseURL: "http://127.0.0.1:1234",
                    modelID: modelNames.first,
                    requiresRemoteConsent: false
                )
            ]
        } catch {
            return []
        }
    }

    private func httpData(url: URL) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 1.5
        let (data, response) = try await httpClient.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }

    private func modelNamesFromOpenAIModels(_ data: Data) -> [String] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = object["data"] as? [[String: Any]] else {
            return []
        }
        return models.compactMap { row in
            (row["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
    }

    private func modelSummary(_ modelNames: [String]) -> String {
        guard !modelNames.isEmpty else { return "" }
        if modelNames.count == 1 {
            return " with \(modelNames[0])"
        }
        return " with \(modelNames.count) models"
    }

    private func sortKey(_ detection: FirstRunProviderDetection) -> String {
        let sourceRank: String = switch detection.source {
        case .ollama: "0"
        case .lmStudio: "1"
        case .environment: "2"
        case .manual: "3"
        }
        return "\(sourceRank):\(detection.title)"
    }
}

private extension Array where Element == FirstRunProviderDetection {
    func uniquedByID() -> [FirstRunProviderDetection] {
        var seen = Set<String>()
        var result: [FirstRunProviderDetection] = []
        for detection in self where !seen.contains(detection.id) {
            seen.insert(detection.id)
            result.append(detection)
        }
        return result
    }
}
