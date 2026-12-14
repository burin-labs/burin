//
//  ModelSelectionSettings.swift
//  BurinCore
//
//  Shared machine-global model selection for every Burin surface.
//

import Foundation

public struct ModelSelectionSettings: Codable, Equatable, Sendable {
    public enum Preference: String, Codable, Equatable, Sendable {
        case automatic
        case user
    }

    public enum LoadResult: Equatable, Sendable {
        case absent
        case value(ModelSelectionSettings)
        case invalid
    }

    public let provider: String
    public let modelID: String
    public let preference: Preference
    public let reasoningEffort: String?

    private enum CodingKeys: String, CodingKey {
        case provider
        case modelID = "modelId"
        case preference
        case reasoningEffort
    }

    public init?(
        provider: String,
        modelID: String,
        preference: Preference,
        reasoningEffort: String? = nil
    ) {
        let provider = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !provider.isEmpty, !modelID.isEmpty else { return nil }
        self.provider = provider
        self.modelID = modelID
        self.preference = preference
        self.reasoningEffort = Self.normalizedOptional(reasoningEffort)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let provider = try container.decode(String.self, forKey: .provider)
        let modelID = try container.decode(String.self, forKey: .modelID)
        let preference = try container.decode(Preference.self, forKey: .preference)
        let reasoningEffort = try container.decodeIfPresent(String.self, forKey: .reasoningEffort)
        guard let normalized = ModelSelectionSettings(
            provider: provider,
            modelID: modelID,
            preference: preference,
            reasoningEffort: reasoningEffort
        ) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "provider and modelId must not be empty")
            )
        }
        self = normalized
    }

    public static func configPath() -> String {
        BurinPlatformPaths.burinFile("config.json")
    }

    public static func load(path: String = configPath()) -> LoadResult {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else { return .absent }
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any] else {
            return .invalid
        }
        guard let block = root[rootKey] else { return .absent }
        guard JSONSerialization.isValidJSONObject(block),
              let blockData = try? JSONSerialization.data(withJSONObject: block),
              let selection = try? JSONDecoder().decode(ModelSelectionSettings.self, from: blockData) else {
            return .invalid
        }
        return .value(selection)
    }

    @discardableResult
    public static func persist(
        _ selection: ModelSelectionSettings,
        path: String = configPath()
    ) throws -> ModelSelectionSettings {
        try BurinConfigFile.update(
            path: path,
            keyPath: [rootKey],
            defaultValue: selection
        ) { current in
            current = selection
        }
    }

    private static let rootKey = "modelSelection"

    private static func normalizedOptional(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty ? nil : normalized
    }
}
