//
//  AgentHandoffArtifact.swift
//  BurinCore
//
//  Typed Harn persona handoff artifacts surfaced through ACP
//  `session/update` events.
//

import Foundation

public struct AgentHandoffArtifact: Codable, Sendable, Equatable {
    public var typeName: String
    public var kind: String
    public var id: String
    public var parentRunID: String?
    public var sourcePersona: String
    public var target: AgentHandoffTarget
    public var task: String
    public var reason: String
    public var evidenceRefs: [AgentHandoffEvidenceRef]
    public var filesOrEntitiesTouched: [String]
    public var openQuestions: [String]
    public var blockedOn: [String]
    public var requestedCapabilities: [String]
    public var allowedSideEffects: [String]
    public var budgetRemaining: AgentHandoffBudgetRemaining?
    public var deadlineCheckback: AgentHandoffDeadlineCheckback?
    public var confidence: Double?
    public var receiptLinks: [AgentHandoffReceiptLink]
    public var createdAt: String?

    enum CodingKeys: String, CodingKey {
        case typeName = "_type"
        case kind
        case id
        case handoffID = "handoff_id"
        case parentRunID = "parent_run_id"
        case sourcePersona = "source_persona"
        case source
        case target
        case targetPersonaOrHuman = "target_persona_or_human"
        case task
        case summary
        case reason
        case evidenceRefs = "evidence_refs"
        case filesOrEntitiesTouched = "files_or_entities_touched"
        case openQuestions = "open_questions"
        case blockedOn = "blocked_on"
        case requestedCapabilities = "requested_capabilities"
        case allowedSideEffects = "allowed_side_effects"
        case budgetRemaining = "budget_remaining"
        case deadlineCheckback = "deadline_checkback"
        case confidence
        case receiptLinks = "receipt_links"
        case createdAt = "created_at"
    }

    public init(
        typeName: String = "handoff_artifact",
        kind: String = "handoff",
        id: String,
        parentRunID: String? = nil,
        sourcePersona: String,
        target: AgentHandoffTarget,
        task: String,
        reason: String,
        evidenceRefs: [AgentHandoffEvidenceRef] = [],
        filesOrEntitiesTouched: [String] = [],
        openQuestions: [String] = [],
        blockedOn: [String] = [],
        requestedCapabilities: [String] = [],
        allowedSideEffects: [String] = [],
        budgetRemaining: AgentHandoffBudgetRemaining? = nil,
        deadlineCheckback: AgentHandoffDeadlineCheckback? = nil,
        confidence: Double? = nil,
        receiptLinks: [AgentHandoffReceiptLink] = [],
        createdAt: String? = nil
    ) {
        self.typeName = typeName
        self.kind = kind
        self.id = id
        self.parentRunID = parentRunID
        self.sourcePersona = sourcePersona
        self.target = target
        self.task = task
        self.reason = reason
        self.evidenceRefs = evidenceRefs
        self.filesOrEntitiesTouched = filesOrEntitiesTouched
        self.openQuestions = openQuestions
        self.blockedOn = blockedOn
        self.requestedCapabilities = requestedCapabilities
        self.allowedSideEffects = allowedSideEffects
        self.budgetRemaining = budgetRemaining
        self.deadlineCheckback = deadlineCheckback
        self.confidence = confidence
        self.receiptLinks = receiptLinks
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        typeName = try container.decodeIfPresent(String.self, forKey: .typeName) ?? "handoff_artifact"
        kind = try container.decodeIfPresent(String.self, forKey: .kind) ?? "handoff"
        id = try container.decodeIfPresent(String.self, forKey: .id)
            ?? container.decodeIfPresent(String.self, forKey: .handoffID)
            ?? ""
        parentRunID = try container.decodeIfPresent(String.self, forKey: .parentRunID)
        sourcePersona = try container.decodeIfPresent(String.self, forKey: .sourcePersona)
            ?? container.decodeIfPresent(String.self, forKey: .source)
            ?? ""
        target = try container.decodeIfPresent(AgentHandoffTarget.self, forKey: .targetPersonaOrHuman)
            ?? container.decodeIfPresent(AgentHandoffTarget.self, forKey: .target)
            ?? AgentHandoffTarget(kind: "persona", id: nil, label: nil, uri: nil)
        task = try container.decodeIfPresent(String.self, forKey: .task)
            ?? container.decodeIfPresent(String.self, forKey: .summary)
            ?? ""
        reason = try container.decodeIfPresent(String.self, forKey: .reason) ?? ""
        evidenceRefs = try container.decodeIfPresent([AgentHandoffEvidenceRef].self, forKey: .evidenceRefs) ?? []
        filesOrEntitiesTouched = try container.decodeIfPresent([String].self, forKey: .filesOrEntitiesTouched) ?? []
        openQuestions = try container.decodeIfPresent([String].self, forKey: .openQuestions) ?? []
        blockedOn = try container.decodeIfPresent([String].self, forKey: .blockedOn) ?? []
        requestedCapabilities = try container.decodeIfPresent([String].self, forKey: .requestedCapabilities) ?? []
        allowedSideEffects = try container.decodeIfPresent([String].self, forKey: .allowedSideEffects) ?? []
        budgetRemaining = try container.decodeIfPresent(
            AgentHandoffBudgetRemaining.self,
            forKey: .budgetRemaining
        )
        deadlineCheckback = try container.decodeIfPresent(
            AgentHandoffDeadlineCheckback.self,
            forKey: .deadlineCheckback
        )
        confidence = try container.decodeIfPresent(Double.self, forKey: .confidence)
        receiptLinks = try container.decodeIfPresent([AgentHandoffReceiptLink].self, forKey: .receiptLinks) ?? []
        createdAt = try container.decodeIfPresent(String.self, forKey: .createdAt)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(typeName, forKey: .typeName)
        try container.encode(kind, forKey: .kind)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(parentRunID, forKey: .parentRunID)
        try container.encode(sourcePersona, forKey: .sourcePersona)
        try container.encode(target, forKey: .targetPersonaOrHuman)
        try container.encode(task, forKey: .task)
        try container.encode(reason, forKey: .reason)
        try container.encode(evidenceRefs, forKey: .evidenceRefs)
        try container.encode(filesOrEntitiesTouched, forKey: .filesOrEntitiesTouched)
        try container.encode(openQuestions, forKey: .openQuestions)
        try container.encode(blockedOn, forKey: .blockedOn)
        try container.encode(requestedCapabilities, forKey: .requestedCapabilities)
        try container.encode(allowedSideEffects, forKey: .allowedSideEffects)
        try container.encodeIfPresent(budgetRemaining, forKey: .budgetRemaining)
        try container.encodeIfPresent(deadlineCheckback, forKey: .deadlineCheckback)
        try container.encodeIfPresent(confidence, forKey: .confidence)
        try container.encode(receiptLinks, forKey: .receiptLinks)
        try container.encodeIfPresent(createdAt, forKey: .createdAt)
    }

    public var createdAtDate: Date? {
        guard let createdAt else { return nil }
        return Self.iso8601Date(from: createdAt)
    }

    public var targetLabel: String {
        target.displayName
    }

    public var deadlineDate: Date? {
        guard let value = deadlineCheckback?.deadline else { return nil }
        return Self.iso8601Date(from: value)
    }

    public var checkbackDate: Date? {
        guard let value = deadlineCheckback?.checkbackAt else { return nil }
        return Self.iso8601Date(from: value)
    }

    public var firstSourceReceipt: AgentHandoffReceiptLink? {
        receiptLinks.first
    }

    public var transcriptSummary: String {
        let targetName = targetLabel.isEmpty ? "unknown" : targetLabel
        let taskText = AgentHandoffRedactor.redacted(task)
        let reasonText = AgentHandoffRedactor.redacted(reason)
        return [
            "Handoff \(id): \(sourcePersona) -> \(targetName)",
            taskText.isEmpty ? nil : "Task: \(taskText)",
            reasonText.isEmpty ? nil : "Reason: \(reasonText)"
        ]
        .compactMap { $0 }
        .joined(separator: "\n")
    }

    private static func iso8601Date(from string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: string) ?? ISO8601DateFormatter().date(from: string)
    }
}

public struct AgentHandoffTarget: Codable, Sendable, Equatable {
    public var kind: String
    public var id: String?
    public var label: String?
    public var uri: String?

    enum CodingKeys: String, CodingKey {
        case kind
        case id
        case label
        case uri
        case ref
        case target
    }

    public init(kind: String, id: String?, label: String?, uri: String?) {
        self.kind = kind
        self.id = id
        self.label = label
        self.uri = uri
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let raw = try? container.decode(String.self) {
            self = Self.from(raw)
            return
        }

        let keyed = try decoder.container(keyedBy: CodingKeys.self)
        kind = try keyed.decodeIfPresent(String.self, forKey: .kind) ?? "persona"
        id = try keyed.decodeIfPresent(String.self, forKey: .id)
            ?? keyed.decodeIfPresent(String.self, forKey: .ref)
            ?? keyed.decodeIfPresent(String.self, forKey: .target)
        label = try keyed.decodeIfPresent(String.self, forKey: .label) ?? id
        uri = try keyed.decodeIfPresent(String.self, forKey: .uri)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(id, forKey: .id)
        try container.encodeIfPresent(label, forKey: .label)
        try container.encodeIfPresent(uri, forKey: .uri)
    }

    public var displayName: String {
        label?.trimmedNonEmpty ?? id?.trimmedNonEmpty ?? uri?.trimmedNonEmpty ?? ""
    }

    private static func from(_ raw: String) -> AgentHandoffTarget {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("human:") {
            let label = String(trimmed.dropFirst("human:".count))
            return AgentHandoffTarget(kind: "human", id: label, label: label, uri: nil)
        }
        if trimmed.hasPrefix("a2a://") {
            return AgentHandoffTarget(kind: "a2a", id: nil, label: trimmed, uri: trimmed)
        }
        if trimmed.hasPrefix("worker://") {
            let label = String(trimmed.dropFirst("worker://".count))
            return AgentHandoffTarget(kind: "worker", id: label, label: label, uri: trimmed)
        }
        let label = trimmed.hasPrefix("persona://")
            ? String(trimmed.dropFirst("persona://".count))
            : trimmed
        return AgentHandoffTarget(kind: "persona", id: label, label: label, uri: nil)
    }
}

public struct AgentHandoffEvidenceRef: Codable, Sendable, Equatable {
    public var artifactID: String?
    public var kind: String?
    public var label: String?
    public var path: String?
    public var uri: String?

    enum CodingKeys: String, SnakeCaseCodingKey { case artifactID, kind, label, path, uri, href }

    public init(
        artifactID: String? = nil,
        kind: String? = nil,
        label: String? = nil,
        path: String? = nil,
        uri: String? = nil
    ) {
        self.artifactID = artifactID
        self.kind = kind
        self.label = label
        self.path = path
        self.uri = uri
    }

    public init(from decoder: Decoder) throws {
        let keyed = try decoder.container(keyedBy: CodingKeys.self)
        artifactID = try keyed.decodeIfPresent(String.self, forKey: .artifactID)
        kind = try keyed.decodeIfPresent(String.self, forKey: .kind)
        label = try keyed.decodeIfPresent(String.self, forKey: .label)
        path = try keyed.decodeIfPresent(String.self, forKey: .path)
        uri = try keyed.decodeIfPresent(String.self, forKey: .uri)
            ?? keyed.decodeIfPresent(String.self, forKey: .href)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(artifactID, forKey: .artifactID)
        try container.encodeIfPresent(kind, forKey: .kind)
        try container.encodeIfPresent(label, forKey: .label)
        try container.encodeIfPresent(path, forKey: .path)
        try container.encodeIfPresent(uri, forKey: .uri)
    }

    public var displayText: String {
        AgentHandoffRedactor.redacted(
            [label, artifactID, path, uri, kind]
                .compactMap { $0?.trimmedNonEmpty }
                .joined(separator: " | ")
        )
    }
}

public struct AgentHandoffBudgetRemaining: Codable, Sendable, Equatable {
    public var tokens: Int?
    public var toolCalls: Int?
    public var dollars: Double?

    enum CodingKeys: String, SnakeCaseCodingKey { case tokens, toolCalls, dollars }

    public init(tokens: Int? = nil, toolCalls: Int? = nil, dollars: Double? = nil) {
        self.tokens = tokens
        self.toolCalls = toolCalls
        self.dollars = dollars
    }
}

public struct AgentHandoffDeadlineCheckback: Codable, Sendable, Equatable {
    public var deadline: String?
    public var checkbackAt: String?

    enum CodingKeys: String, SnakeCaseCodingKey { case deadline, checkbackAt }

    public init(deadline: String? = nil, checkbackAt: String? = nil) {
        self.deadline = deadline
        self.checkbackAt = checkbackAt
    }
}

public struct AgentHandoffReceiptLink: Codable, Sendable, Equatable {
    public var kind: String
    public var label: String?
    public var runID: String?
    public var artifactID: String?
    public var path: String?
    public var href: String?
    public var status: String?
    public var summary: String?

    enum CodingKeys: String, SnakeCaseCodingKey {
        case kind, label, runID, artifactID, path, href, status, summary
    }

    public init(
        kind: String = "run_receipt",
        label: String? = nil,
        runID: String? = nil,
        artifactID: String? = nil,
        path: String? = nil,
        href: String? = nil,
        status: String? = nil,
        summary: String? = nil
    ) {
        self.kind = kind
        self.label = label
        self.runID = runID
        self.artifactID = artifactID
        self.path = path
        self.href = href
        self.status = status
        self.summary = summary
    }

    public var displayText: String {
        AgentHandoffRedactor.redacted(
            [label, runID, artifactID, path, href, status, summary]
                .compactMap { $0?.trimmedNonEmpty }
                .joined(separator: " | ")
        )
    }
}

public struct HandoffEventEntry: Identifiable, Sendable, Equatable {
    public let id: UUID
    public var artifactID: String?
    public var handoff: AgentHandoffArtifact
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        artifactID: String? = nil,
        handoff: AgentHandoffArtifact,
        createdAt: Date? = nil
    ) {
        self.id = id
        self.artifactID = artifactID
        self.handoff = handoff
        self.createdAt = createdAt ?? handoff.createdAtDate ?? Date()
    }

    public init?(payload: HarnACPHandoffUpdateMetaHarn) {
        guard var handoff = AgentHandoffArtifact.decode(from: .object(payload.handoff)) else { return nil }
        if handoff.id.isEmpty {
            handoff.id = payload.handoffId
        }
        self.init(artifactID: payload.artifactId, handoff: handoff)
    }
}

public enum AgentHandoffRedactor {
    private static let secretPatterns = [
        #"gh[opsu]_[A-Za-z0-9_]{8,}"#,
        #"xox[baprs]-[A-Za-z0-9-]{8,}"#,
        #"(?s)-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----"#
    ]
    private static let secretRegexes = secretPatterns.compactMap { try? NSRegularExpression(pattern: $0) }

    public static func redacted(_ value: String) -> String {
        var output = value
        for regex in secretRegexes {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(
                in: output,
                range: range,
                withTemplate: "[redacted]"
            )
        }
        return CredentialSecretValueRedactor.redactValues(in: output)
    }
}

private extension AgentHandoffArtifact {
    static func decode(from value: ACPValue) -> AgentHandoffArtifact? {
        guard let jsonObject = value.jsonObject,
              JSONSerialization.isValidJSONObject(jsonObject),
              let data = try? JSONSerialization.data(withJSONObject: jsonObject)
        else {
            return nil
        }
        return try? JSONDecoder().decode(AgentHandoffArtifact.self, from: data)
    }
}
