//
//  PersonaHandoffModels.swift
//  burin
//
//  IDE inbox model and local action ledger for typed Harn persona handoffs.
//

import BurinCore
import Foundation

extension Notification.Name {
    static let personaHandoffArrived = Notification.Name("burin.personaHandoffArrived")
}

enum PersonaHandoffNotificationUserInfoKey {
    static let projectRoot = "projectRoot"
    static let event = "event"
}

enum PersonaHandoffStatus: String, Codable, Equatable {
    case pending
    case stale
    case accepted
    case rejected
    case clarificationRequested = "clarification_requested"
    case reassigned
    case convertedToIssue = "converted_to_issue"
    case resolved

    var isOpen: Bool {
        switch self {
        case .pending, .stale, .clarificationRequested, .reassigned, .convertedToIssue:
            return true
        case .accepted, .rejected, .resolved:
            return false
        }
    }

    var label: String {
        switch self {
        case .pending:
            return String(localized: "Pending")
        case .stale:
            return String(localized: "Stale")
        case .accepted:
            return String(localized: "Accepted")
        case .rejected:
            return String(localized: "Rejected")
        case .clarificationRequested:
            return String(localized: "Clarification")
        case .reassigned:
            return String(localized: "Reassigned")
        case .convertedToIssue:
            return String(localized: "Issue")
        case .resolved:
            return String(localized: "Resolved")
        }
    }
}

enum PersonaHandoffActionKind: String, Codable, Equatable, CaseIterable {
    case accept
    case reject
    case askClarification = "ask_clarification"
    case reassign
    case convertToIssue = "convert_to_issue"
    case resolve

    var status: PersonaHandoffStatus {
        switch self {
        case .accept:
            return .accepted
        case .reject:
            return .rejected
        case .askClarification:
            return .clarificationRequested
        case .reassign:
            return .reassigned
        case .convertToIssue:
            return .convertedToIssue
        case .resolve:
            return .resolved
        }
    }
}

struct PersonaHandoffActionRecord: Codable, Identifiable, Equatable {
    let id: UUID
    let handoffID: String
    let kind: PersonaHandoffActionKind
    let actor: String?
    let note: String?
    let reassignedTarget: String?
    let downstreamReceipt: AgentHandoffReceiptLink?
    let createdAt: Date

    enum CodingKeys: String, SnakeCaseCodingKey {
        case id, handoffID, kind, actor, note, reassignedTarget, downstreamReceipt, createdAt
    }

    init(
        id: UUID = UUID(),
        handoffID: String,
        kind: PersonaHandoffActionKind,
        actor: String?,
        note: String? = nil,
        reassignedTarget: String? = nil,
        downstreamReceipt: AgentHandoffReceiptLink? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.handoffID = handoffID
        self.kind = kind
        self.actor = actor
        self.note = note
        self.reassignedTarget = reassignedTarget
        self.downstreamReceipt = downstreamReceipt
        self.createdAt = createdAt
    }
}

struct HandoffRequestSummary: Identifiable, Equatable {
    let event: HandoffEventEntry
    let latestAction: PersonaHandoffActionRecord?
    let evaluatedAt: Date

    var id: String { event.handoff.id }
    var handoff: AgentHandoffArtifact { event.handoff }

    var title: String {
        String(localized: "\(handoff.sourcePersona) -> \(handoff.targetLabel.isEmpty ? "unknown" : handoff.targetLabel)")
    }

    var task: String {
        AgentHandoffRedactor.redacted(handoff.task)
    }

    var reason: String {
        AgentHandoffRedactor.redacted(handoff.reason)
    }

    var status: PersonaHandoffStatus {
        if let latestAction {
            return latestAction.kind.status
        }
        if let staleAt = handoff.deadlineDate ?? handoff.checkbackDate, staleAt <= evaluatedAt {
            return .stale
        }
        return .pending
    }

    var requestedAtText: String {
        event.createdAt.formatted(date: .abbreviated, time: .shortened)
    }

    var deadlineText: String? {
        guard let deadline = handoff.deadlineDate ?? handoff.checkbackDate else { return nil }
        return deadline.formatted(date: .abbreviated, time: .shortened)
    }

    var evidenceTexts: [String] {
        handoff.evidenceRefs.map(\.displayText).filter { !$0.isEmpty }
    }

    var openQuestionTexts: [String] {
        handoff.openQuestions.map(AgentHandoffRedactor.redacted)
    }

    var allowedSideEffectTexts: [String] {
        handoff.allowedSideEffects.map(AgentHandoffRedactor.redacted)
    }

    var sourceReceiptTexts: [String] {
        var values = handoff.receiptLinks.map(\.displayText).filter { !$0.isEmpty }
        if let parentRunID = handoff.parentRunID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !parentRunID.isEmpty {
            values.insert("parent_run_id=\(parentRunID)", at: 0)
        }
        return values
    }

    var sourceReceipts: [AgentHandoffReceiptLink] {
        handoff.receiptLinks
    }

    var downstreamReceiptText: String? {
        latestAction?.downstreamReceipt?.displayText
    }

    func isAssigned(to reviewer: String?, currentPersona: String?) -> Bool {
        let normalizedReviewer = reviewer?.normalizedAssignee
        let normalizedPersona = currentPersona?.normalizedAssignee
        let targetValues = [
            handoff.target.id,
            handoff.target.label,
            handoff.target.uri
        ].compactMap { $0?.normalizedAssignee }

        switch handoff.target.kind {
        case "human":
            guard let normalizedReviewer else { return true }
            return targetValues.isEmpty || targetValues.contains(normalizedReviewer)
        case "persona":
            guard let normalizedPersona else { return true }
            return targetValues.isEmpty || targetValues.contains(normalizedPersona)
        default:
            return true
        }
    }
}

struct PersonaHandoffInboxFilter {
    let reviewer: String?
    let currentPersona: String?
    let now: Date

    func visible(
        events: [HandoffEventEntry],
        latestActions: [String: PersonaHandoffActionRecord]
    ) -> [HandoffRequestSummary] {
        events
            .map { event in
                HandoffRequestSummary(
                    event: event,
                    latestAction: latestActions[event.handoff.id],
                    evaluatedAt: now
                )
            }
            .filter { $0.status.isOpen && $0.isAssigned(to: reviewer, currentPersona: currentPersona) }
            .sorted { lhs, rhs in
                if lhs.event.createdAt == rhs.event.createdAt {
                    return lhs.id < rhs.id
                }
                return lhs.event.createdAt > rhs.event.createdAt
            }
    }
}

final class PersonaHandoffActionStore {
    private let fileURL: URL
    private let projectRoot: String
    private let queue = DispatchQueue(label: "burin.personaHandoffActionStore")

    init(projectRoot: String) {
        self.projectRoot = projectRoot
        fileURL = URL(fileURLWithPath: projectRoot)
            .appendingPathComponent(".burin/handoffs", isDirectory: true)
            .appendingPathComponent("actions.jsonl")
    }

    func append(_ record: PersonaHandoffActionRecord) throws {
        try queue.sync {
            try BurinGitignoreManager.ensureProjectBurinSubdirectory(
                projectRoot: projectRoot,
                relativePath: "handoffs"
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(record)
            guard var line = String(data: data, encoding: .utf8) else { return }
            line.append("\n")
            if FileManager.default.fileExists(atPath: fileURL.path) {
                let handle = try FileHandle(forWritingTo: fileURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(line.utf8))
            } else {
                try line.write(to: fileURL, atomically: true, encoding: .utf8)
            }
        }
    }

    func records() -> [PersonaHandoffActionRecord] {
        queue.sync {
            guard let data = try? Data(contentsOf: fileURL),
                  let text = String(data: data, encoding: .utf8) else {
                return []
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return text
                .split(whereSeparator: \.isNewline)
                .compactMap { line in
                    try? decoder.decode(PersonaHandoffActionRecord.self, from: Data(line.utf8))
                }
        }
    }

    func latestByHandoffID() -> [String: PersonaHandoffActionRecord] {
        records().reduce(into: [:]) { partialResult, record in
            guard let existing = partialResult[record.handoffID] else {
                partialResult[record.handoffID] = record
                return
            }
            if existing.createdAt <= record.createdAt {
                partialResult[record.handoffID] = record
            }
        }
    }
}

private extension String {
    var normalizedAssignee: String {
        trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
