//
//  HarnContextSnapshot.swift
//  BurinCore
//
//  Read-only host projection of the live context assembled by Harn.
//

import Foundation

public struct HarnContextLayerSnapshot: Codable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let tokenCeiling: Int
    public let body: String
    public let estimatedTokens: Int

    public var overBudget: Bool { estimatedTokens > tokenCeiling }

    public init(id: String, title: String, tokenCeiling: Int, body: String, estimatedTokens: Int) {
        self.id = id
        self.title = title
        self.tokenCeiling = tokenCeiling
        self.body = body
        self.estimatedTokens = estimatedTokens
    }

    init?(value: ACPValue) {
        guard let object = value.objectValue,
              let id = object["id"]?.stringValue,
              let title = object["title"]?.stringValue,
              let tokenCeiling = object["token_ceiling"]?.intValue,
              let body = object["body"]?.stringValue,
              let estimatedTokens = object["estimated_tokens"]?.intValue else {
            return nil
        }
        self.init(
            id: id,
            title: title,
            tokenCeiling: tokenCeiling,
            body: body,
            estimatedTokens: estimatedTokens
        )
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case id, title, tokenCeiling, body, estimatedTokens
    }
}

public struct HarnContextSnapshot: Codable, Equatable, Sendable {
    public static let schemaIdentifier = "burin.context_snapshot.v1"

    public let schema: String
    public let assembledAt: Date
    public let projectRoot: String
    public let systemPrompt: String
    public let layers: [HarnContextLayerSnapshot]

    public var totalTokens: Int { layers.reduce(0) { $0 + $1.estimatedTokens } }
    public var totalCeiling: Int { layers.reduce(0) { $0 + $1.tokenCeiling } }
    public var anyOverBudget: Bool { layers.contains(where: \.overBudget) }

    public init(
        assembledAt: Date,
        projectRoot: String,
        systemPrompt: String,
        layers: [HarnContextLayerSnapshot]
    ) {
        self.schema = Self.schemaIdentifier
        self.assembledAt = assembledAt
        self.projectRoot = projectRoot
        self.systemPrompt = systemPrompt
        self.layers = layers
    }

    init?(checkpoint: [String: ACPValue]) {
        guard checkpoint["schema"]?.stringValue == Self.schemaIdentifier,
              let assembledAtRaw = checkpoint["assembled_at"]?.stringValue,
              let assembledAt = Self.parseDate(assembledAtRaw),
              let projectRoot = checkpoint["project_root"]?.stringValue,
              let systemPrompt = checkpoint["system_prompt"]?.stringValue,
              let layerValues = checkpoint["layers"]?.arrayValue else {
            return nil
        }
        let layers = layerValues.compactMap(HarnContextLayerSnapshot.init(value:))
        guard layers.count == layerValues.count else { return nil }
        self.init(
            assembledAt: assembledAt,
            projectRoot: projectRoot,
            systemPrompt: systemPrompt,
            layers: layers
        )
    }

    private static func parseDate(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) {
            return date
        }
        return ISO8601DateFormatter().date(from: value)
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case schema, assembledAt, projectRoot, systemPrompt, layers
    }
}

public final class HarnContextSnapshotStore {
    private let fileManager: FileManager

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    public func write(_ snapshot: HarnContextSnapshot, workspaceRoot: String) throws {
        let url = try snapshotURL(workspaceRoot: workspaceRoot)
        try fileManager.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(snapshot).write(to: url, options: .atomic)
    }

    public func read(workspaceRoot: String) -> HarnContextSnapshot? {
        guard let url = try? snapshotURL(workspaceRoot: workspaceRoot),
              fileManager.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(HarnContextSnapshot.self, from: data)
    }

    public func clear(workspaceRoot: String) throws {
        let url = try snapshotURL(workspaceRoot: workspaceRoot)
        if fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
    }

    private func snapshotURL(workspaceRoot: String) throws -> URL {
        let trimmed = workspaceRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "." else {
            throw HarnContextSnapshotStoreError.emptyWorkspaceRoot
        }
        return URL(fileURLWithPath: trimmed).standardizedFileURL
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("last-context.json")
    }
}

public enum HarnContextSnapshotStoreError: LocalizedError, Equatable {
    case emptyWorkspaceRoot

    public var errorDescription: String? {
        switch self {
        case .emptyWorkspaceRoot: return "Workspace root was empty."
        }
    }
}
