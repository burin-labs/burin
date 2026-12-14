//
//  ContextPackSuggestion.swift
//  BurinCore
//
//  Codable mirror of the `_type: "context_pack_suggestion"` artifact emitted
//  by Harn's friction/context-pack pipeline (Harn issue #452, see
//  ~/projects/harn/crates/harn-vm/src/orchestration/friction.rs). Burin
//  reviews these suggestions in the same inbox as workflow crystallization
//  candidates because they represent the same product loop:
//
//      repeated friction → structured signal → reviewable proposal → accept
//
//  The accepted manifest is what becomes a context pack the IDE loads
//  before future agent sessions.
//

import Foundation

public enum ContextPackSuggestionConstants {
    public static let typeMarker = "context_pack_suggestion"
    public static let manifestSchemaVersionFloor = 1
}

public struct ContextPackTrigger: Codable, Sendable, Equatable, Hashable {
    public let kind: String
    public let source: String?
    public let matchHint: String?

    public init(kind: String, source: String?, matchHint: String?) {
        self.kind = kind
        self.source = source
        self.matchHint = matchHint
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case kind, source, matchHint }
}

public struct ContextPackInput: Codable, Sendable, Equatable, Hashable {
    public let name: String
    public let description: String?
    public let required: Bool
    public let source: String?
}

public struct ContextPackQuery: Codable, Sendable, Equatable, Identifiable {
    public var id: String { rawId }
    public let rawId: String
    public let label: String?
    public let provider: String?
    public let query: String
    public let outputSlot: String?

    public init(rawId: String, label: String?, provider: String?, query: String, outputSlot: String?) {
        self.rawId = rawId
        self.label = label
        self.provider = provider
        self.query = query
        self.outputSlot = outputSlot
    }

    enum CodingKeys: String, CodingKey {
        case rawId = "id"
        case label
        case provider
        case query
        case outputSlot = "output_slot"
    }
}

public struct ContextPackDoc: Codable, Sendable, Equatable, Identifiable {
    public var id: String { rawId }
    public let rawId: String
    public let title: String?
    public let url: String?
    public let path: String?
    public let freshness: String?

    public init(rawId: String, title: String?, url: String?, path: String?, freshness: String?) {
        self.rawId = rawId
        self.title = title
        self.url = url
        self.path = path
        self.freshness = freshness
    }

    enum CodingKeys: String, CodingKey {
        case rawId = "id"
        case title
        case url
        case path
        case freshness
    }
}

public struct ContextPackTool: Codable, Sendable, Equatable, Hashable {
    public let name: String
    public let capability: String?
    public let purpose: String?
    public let deterministic: Bool
}

public struct ContextPackRefreshPolicy: Codable, Sendable, Equatable {
    public let mode: String
    public let interval: String?
    public let staleAfter: String?

    public init(mode: String, interval: String?, staleAfter: String?) {
        self.mode = mode
        self.interval = interval
        self.staleAfter = staleAfter
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case mode, interval, staleAfter }
}

public struct ContextPackSecretRef: Codable, Sendable, Equatable, Hashable {
    public let name: String
    public let capability: String?
    public let required: Bool
}

public struct ContextPackOutputSlot: Codable, Sendable, Equatable, Hashable {
    public let name: String
    public let description: String?
    public let artifactKind: String?

    enum CodingKeys: String, SnakeCaseCodingKey { case name, description, artifactKind }
}

public struct ContextPackReviewPolicy: Codable, Sendable, Equatable {
    public let owner: String?
    public let approvalRequired: Bool
    public let privacyNotes: [String]

    enum CodingKeys: String, SnakeCaseCodingKey { case owner, approvalRequired, privacyNotes }
}

public struct ContextPackManifest: Codable, Sendable, Equatable {
    public let version: Int
    public let id: String
    public let name: String
    public let description: String?
    public let owner: String
    public let triggers: [ContextPackTrigger]
    public let inputs: [ContextPackInput]
    public let includedQueries: [ContextPackQuery]
    public let includedDocs: [ContextPackDoc]
    public let includedTools: [ContextPackTool]
    public let refreshPolicy: ContextPackRefreshPolicy
    public let secrets: [ContextPackSecretRef]
    public let capabilities: [String]
    public let outputSlots: [ContextPackOutputSlot]
    public let fallbackInstructions: String?
    public let review: ContextPackReviewPolicy?

    enum CodingKeys: String, SnakeCaseCodingKey {
        case version, id, name, description, owner, triggers, inputs, includedQueries, includedDocs,
            includedTools, refreshPolicy, secrets, capabilities, outputSlots, fallbackInstructions, review
    }
}

public struct ContextPackSuggestionEvidence: Codable, Sendable, Equatable, Identifiable {
    public var id: String { eventId }
    public let eventId: String
    public let kind: String
    public let source: String?
    public let tool: String?
    public let provider: String?
    public let redactedSummary: String
    public let runId: String?
    public let traceId: String?
    public let estimatedCostUsd: Double?
    public let estimatedTimeMs: Int?

    enum CodingKeys: String, SnakeCaseCodingKey {
        case eventId, kind, source, tool, provider, redactedSummary, runId, traceId, estimatedCostUsd,
            estimatedTimeMs
    }
}

public struct ContextPackEstimatedSavings: Codable, Sendable, Equatable {
    public let occurrences: Int
    public let estimatedTimeSavedMs: Int
    public let estimatedCostSavedUsd: Double

    enum CodingKeys: String, SnakeCaseCodingKey {
        case occurrences, estimatedTimeSavedMs, estimatedCostSavedUsd
    }
}

public struct ContextPackSuggestion: Codable, Sendable, Equatable, Identifiable {
    public var id: String { suggestionId }

    public let typeName: String
    public let suggestionId: String
    public let title: String
    public let recommendedArtifact: String
    public let confidence: Double
    public let candidateManifest: ContextPackManifest
    public let evidence: [ContextPackSuggestionEvidence]
    public let examples: [String]
    public let estimatedSavings: ContextPackEstimatedSavings
    public let riskPrivacyNotes: [String]
    public let sourceEventIds: [String]
    public let createdAt: String

    enum CodingKeys: String, CodingKey {
        case typeName = "_type"
        case suggestionId = "id"
        case title
        case recommendedArtifact = "recommended_artifact"
        case confidence
        case candidateManifest = "candidate_manifest"
        case evidence
        case examples
        case estimatedSavings = "estimated_savings"
        case riskPrivacyNotes = "risk_privacy_notes"
        case sourceEventIds = "source_event_ids"
        case createdAt = "created_at"
    }
}
