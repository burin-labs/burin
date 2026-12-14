//
//  PatternLearningModels.swift
//  BurinCore
//
//  Thin read-side models for Harn-owned cross-session pattern knowledge.
//

import Foundation

public struct PatternLearningProposal: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var kind: String
    public var source: String
    public var name: String
    public var title: String
    public var description: String
    public var whenToUse: String
    public var body: String
    public var support: Int
    public var samplePrompts: [String]
    public var toolSequence: [String]
    public var createdAt: String
    public var lastSeenAt: String

    public init(
        id: String,
        kind: String = "skill",
        source: String,
        name: String,
        title: String,
        description: String,
        whenToUse: String,
        body: String,
        support: Int,
        samplePrompts: [String],
        toolSequence: [String],
        createdAt: String = "",
        lastSeenAt: String = ""
    ) {
        self.id = id
        self.kind = kind
        self.source = source
        self.name = name
        self.title = title
        self.description = description
        self.whenToUse = whenToUse
        self.body = body
        self.support = support
        self.samplePrompts = samplePrompts
        self.toolSequence = toolSequence
        self.createdAt = createdAt
        self.lastSeenAt = lastSeenAt
    }
}

public struct PatternLearningPending: Codable, Equatable, Sendable {
    public var generatedAt: String
    public var proposals: [PatternLearningProposal]

    public init(generatedAt: String = "", proposals: [PatternLearningProposal] = []) {
        self.generatedAt = generatedAt
        self.proposals = proposals
    }
}

public struct PatternLearningStats: Equatable, Sendable {
    public let enabled: Bool
    public let observationCount: Int
    public let pendingCount: Int
    public let observationCap: Int
    public let skillRoot: String

    public init(
        enabled: Bool,
        observationCount: Int,
        pendingCount: Int,
        observationCap: Int,
        skillRoot: String
    ) {
        self.enabled = enabled
        self.observationCount = observationCount
        self.pendingCount = pendingCount
        self.observationCap = observationCap
        self.skillRoot = skillRoot
    }
}

public enum PatternLearningSnapshotReaderError: LocalizedError, Equatable {
    case emptyWorkspaceRoot

    public var errorDescription: String? {
        switch self {
        case .emptyWorkspaceRoot:
            return "Workspace root was empty."
        }
    }
}

public final class PatternLearningSnapshotReader {
    public static let observationCap = 500
    public static let memoryEventsRelativePath = ".harn/memory/project/pattern-learning/events.jsonl"

    private let projectRoot: String
    private let memoryEventsURL: URL
    private let fileManager: FileManager

    public init(projectRoot: String, fileManager: FileManager = .default) throws {
        let trimmed = projectRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "." else {
            throw PatternLearningSnapshotReaderError.emptyWorkspaceRoot
        }
        let rootURL = URL(fileURLWithPath: trimmed, isDirectory: true).standardizedFileURL
        self.projectRoot = rootURL.path
        self.memoryEventsURL = rootURL
            .appendingPathComponent(".harn", isDirectory: true)
            .appendingPathComponent("memory", isDirectory: true)
            .appendingPathComponent("project", isDirectory: true)
            .appendingPathComponent("pattern-learning", isDirectory: true)
            .appendingPathComponent("events.jsonl")
        self.fileManager = fileManager
    }

    public var memoryEventsPath: String { memoryEventsURL.path }

    public var acceptedSkillRootPath: String {
        URL(fileURLWithPath: projectRoot, isDirectory: true)
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent("skills", isDirectory: true)
            .path
    }

    public func loadPending() -> PatternLearningPending {
        let proposals = activeValues()
            .compactMap(\.proposal)
            .sorted { lhs, rhs in
                if lhs.support != rhs.support {
                    return lhs.support > rhs.support
                }
                return lhs.id < rhs.id
            }
        let generatedAt = proposals.map(\.lastSeenAt).max() ?? ""
        return PatternLearningPending(generatedAt: generatedAt, proposals: proposals)
    }

    public func stats() -> PatternLearningStats {
        let values = activeValues().filter(\.isPatternLearningRecord)
        let enabled = values
            .filter { $0.recordKind == "state" }
            .max { ($0.updatedAt ?? "") < ($1.updatedAt ?? "") }?
            .enabled ?? true
        let observationCount = values.filter { $0.recordKind == "observation" }.count
        let pendingCount = values.filter { $0.recordKind == "pending" }.count
        return PatternLearningStats(
            enabled: enabled,
            observationCount: observationCount,
            pendingCount: pendingCount,
            observationCap: Self.observationCap,
            skillRoot: acceptedSkillRootPath
        )
    }

    private func activeValues() -> [PatternLearningMemoryValue] {
        guard let data = fileManager.contents(atPath: memoryEventsURL.path),
              let text = String(data: data, encoding: .utf8) else {
            return []
        }
        let decoder = Self.jsonDecoder()
        var stores: [String: PatternLearningMemoryValue] = [:]
        var forgottenIDs = Set<String>()
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let lineData = String(rawLine).data(using: .utf8),
                  let event = try? decoder.decode(PatternLearningMemoryEvent.self, from: lineData) else {
                continue
            }
            switch event.type {
            case "store":
                if let id = event.id, let value = event.value {
                    stores[id] = value
                }
            case "forget":
                forgottenIDs.formUnion(event.forgottenIDs)
            default:
                continue
            }
        }
        return stores
            .filter { !forgottenIDs.contains($0.key) }
            .map(\.value)
    }

    private static func jsonDecoder() -> JSONDecoder {
        JSONDecoder()
    }
}

private struct PatternLearningMemoryEvent: Decodable {
    var type: String
    var id: String?
    var value: PatternLearningMemoryValue?
    var forgottenIDs: [String]

    enum CodingKeys: String, SnakeCaseCodingKey { case type, id, value, forgottenIDs }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decode(String.self, forKey: .type)
        id = try container.decodeIfPresent(String.self, forKey: .id)
        value = try container.decodeIfPresent(PatternLearningMemoryValue.self, forKey: .value)
        forgottenIDs = try container.decodeIfPresent([String].self, forKey: .forgottenIDs) ?? []
    }
}

private struct PatternLearningMemoryValue: Decodable {
    var schema: String?
    var recordKindRaw: String?
    var kind: String?
    var id: String?
    var source: String?
    var name: String?
    var title: String?
    var description: String?
    var whenToUse: String?
    var body: String?
    var support: Int?
    var samplePrompts: [String]?
    var toolSequence: [String]?
    var createdAt: String?
    var lastSeenAt: String?
    var enabled: Bool?
    var updatedAt: String?

    var isPatternLearningRecord: Bool {
        schema == "harn.pattern_learning.v1"
    }

    var recordKind: String {
        if let recordKindRaw, !recordKindRaw.isEmpty {
            return recordKindRaw
        }
        switch kind {
        case "state", "observation", "pending":
            return kind ?? ""
        default:
            return ""
        }
    }

    var proposal: PatternLearningProposal? {
        guard schema == "harn.pattern_learning.v1",
              recordKind == "pending",
              let id,
              let source,
              let name,
              let title else {
            return nil
        }
        let proposalKind = (kind == nil || kind == "pending") ? "skill" : kind ?? "skill"
        return PatternLearningProposal(
            id: id,
            kind: proposalKind,
            source: source,
            name: name,
            title: title,
            description: description ?? "",
            whenToUse: whenToUse ?? "",
            body: body ?? "",
            support: support ?? 0,
            samplePrompts: samplePrompts ?? [],
            toolSequence: toolSequence ?? [],
            createdAt: createdAt ?? "",
            lastSeenAt: lastSeenAt ?? ""
        )
    }

    enum CodingKeys: String, CodingKey {
        case schema
        case recordKindRaw = "record_kind"
        case kind
        case id
        case source
        case name
        case title
        case description
        case whenToUse = "when_to_use"
        case body
        case support
        case samplePrompts = "sample_prompts"
        case toolSequence = "tool_sequence"
        case createdAt = "created_at"
        case lastSeenAt = "last_seen_at"
        case enabled
        case updatedAt = "updated_at"
    }
}
