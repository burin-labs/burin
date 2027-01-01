//
//  LocalLLMSettings.swift
//  burin
//
//  Shared helpers for the OpenAI-compatible local model server.
//

import Foundation
import BurinCore

enum LocalLLMSettings {
    static let baseURLDefaultsKey = "burin_localLLMBaseURL"
    static let modelIDDefaultsKey = "burin_localLLMModelID"
    static let discoveredModelsDefaultsKey = "burin_localLLMDiscoveredModels"

    static let baseURLEnvKey = "LOCAL_LLM_BASE_URL"
    static let modelIDEnvKey = "LOCAL_LLM_MODEL"

    struct RemoteModel: Codable, Equatable {
        let id: String
        let name: String
    }

    static func configuredBaseURL(userDefaults: UserDefaults = .standard) -> String? {
        nonEmpty(
            userDefaults.string(forKey: baseURLDefaultsKey)
                ?? ProcessInfo.processInfo.environment[baseURLEnvKey]
                ?? loadDotEnv()[baseURLEnvKey]
        ).map(normalizedBaseURL)
    }

    static func configuredModelID(userDefaults: UserDefaults = .standard) -> String? {
        nonEmpty(
            userDefaults.string(forKey: modelIDDefaultsKey)
                ?? ProcessInfo.processInfo.environment[modelIDEnvKey]
                ?? loadDotEnv()[modelIDEnvKey]
        )
    }

    static func isConfigured(userDefaults: UserDefaults = .standard) -> Bool {
        configuredBaseURL(userDefaults: userDefaults) != nil && configuredModelID(userDefaults: userDefaults) != nil
    }

    static func loadDiscoveredModels(userDefaults: UserDefaults = .standard) -> [RemoteModel] {
        guard let data = userDefaults.data(forKey: discoveredModelsDefaultsKey),
              let decoded = try? JSONDecoder().decode([RemoteModel].self, from: data) else {
            return []
        }
        return decoded
    }

    static func saveDiscoveredModels(_ models: [RemoteModel], userDefaults: UserDefaults = .standard) {
        let deduped = Array(Dictionary(grouping: models.filter { !$0.id.isEmpty }, by: \.id).compactMap { $0.value.first })
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        guard let data = try? JSONEncoder().encode(deduped) else { return }
        userDefaults.set(data, forKey: discoveredModelsDefaultsKey)
    }

    static func discoveredLLMModels(userDefaults: UserDefaults = .standard) -> [LLMModel] {
        loadDiscoveredModels(userDefaults: userDefaults).map {
            LLMModel(
                id: $0.id,
                name: $0.name,
                provider: .local,
                capabilities: [.tools, .streaming],
                contextWindow: 32_768,
                runtimeContextWindow: 32_768,
                streamTimeout: 300
            )
        }
    }

    static func configuredLLMModel(userDefaults: UserDefaults = .standard) -> LLMModel? {
        guard let modelId = configuredModelID(userDefaults: userDefaults) else { return nil }
        let knownName = loadDiscoveredModels(userDefaults: userDefaults).first(where: { $0.id == modelId })?.name
            ?? modelId
        return LLMModel(
            id: modelId,
            name: knownName,
            provider: .local,
            capabilities: [.tools, .streaming],
            contextWindow: 32_768,
            runtimeContextWindow: 32_768,
            streamTimeout: 300
        )
    }

    static func fetchModels(baseURL: String) async throws -> [RemoteModel] {
        guard let url = modelsURL(from: baseURL) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let rows = payload?["data"] as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard let id = row["id"] as? String, !id.isEmpty else { return nil }
            return RemoteModel(id: id, name: id)
        }
    }

    static func saveConfiguration(baseURL: String, modelID: String, userDefaults: UserDefaults = .standard) {
        userDefaults.set(normalizedBaseURL(baseURL), forKey: baseURLDefaultsKey)
        userDefaults.set(modelID.trimmingCharacters(in: .whitespacesAndNewlines), forKey: modelIDDefaultsKey)
    }

    private static func modelsURL(from baseURL: String) -> URL? {
        guard let url = URL(string: normalizedBaseURL(baseURL)) else { return nil }
        return url.appending(path: "v1").appending(path: "models")
    }

    private static func nonEmpty(_ value: String?) -> String? {
        value.trimmedNonEmpty
    }

    private static func normalizedBaseURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix("/v1") {
            return String(trimmed.dropLast(3))
        }
        if trimmed.hasSuffix("/v1/") {
            return String(trimmed.dropLast(4))
        }
        return trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static func loadDotEnv() -> [String: String] {
        let working = FileManager.default.currentDirectoryPath
        let candidates = [
            Bundle.main.bundlePath + "/../../.env"
        ] + (WorkspaceTrustStore.shared.allowsProjectPrograms(in: working) ? [working + "/.env"] : []) + [
            NSHomeDirectory() + "/projects/burin-code/.env"
        ]

        for path in candidates {
            let resolved = (path as NSString).standardizingPath
            guard let contents = try? String(contentsOfFile: resolved, encoding: .utf8) else { continue }
            var result: [String: String] = [:]
            for line in contents.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
                let parts = trimmed.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { continue }
                result[String(parts[0]).trimmingCharacters(in: .whitespaces)] =
                    String(parts[1]).trimmingCharacters(in: .whitespaces)
            }
            if !result.isEmpty {
                return result
            }
        }
        return [:]
    }
}
