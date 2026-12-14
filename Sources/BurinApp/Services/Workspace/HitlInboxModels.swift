//
//  HitlInboxModels.swift
//  burin
//
//  Models and decoding helpers for the SwiftUI HITL inbox.
//

import BurinCore
import Foundation

extension Notification.Name {
    static let hitlRequestArrived = Notification.Name("burin.hitlRequestArrived")
}

enum HitlNotificationUserInfoKey {
    static let projectRoot = "projectRoot"
    static let request = "request"
}

enum HitlRequestKind: String, CaseIterable, Decodable, Equatable {
    case question
    case approval
    case dualControl = "dual_control"
    case escalation

    var iconName: String {
        switch self {
        case .question:
            return "questionmark.circle"
        case .approval:
            return "checkmark.shield"
        case .dualControl:
            return "person.2.badge.key"
        case .escalation:
            return "arrow.up.right.circle"
        }
    }

    var title: String {
        switch self {
        case .question:
            return String(localized: "Question")
        case .approval:
            return String(localized: "Approval")
        case .dualControl:
            return String(localized: "Dual control")
        case .escalation:
            return String(localized: "Escalation")
        }
    }
}

enum HitlResponseAction: Equatable {
    case answer(String)
    case approve
    case deny
    case escalateFurther
    case resolve
}

struct HitlActionDescriptor: Equatable {
    let title: String
    let action: HitlResponseAction
    let isPrimary: Bool
}

enum HitlControlDescriptor: Equatable {
    case answer(prompt: String, submitTitle: String)
    case buttons([HitlActionDescriptor])
}

struct HitlResponsePayload: Encodable, Equatable {
    let requestID: String
    let answer: String?
    let approved: Bool?
    let accepted: Bool?
    let reviewer: String?
    let reason: String?

    enum CodingKeys: String, SnakeCaseCodingKey {
        case requestID, answer, approved, accepted, reviewer, reason
    }
}

struct HitlRequestSummary: Identifiable, Equatable, Sendable {
    let id: String
    let requestID: String
    let traceID: String
    let kind: HitlRequestKind
    let agentLabel: String
    let title: String
    let context: String?
    let requestedAt: Date?
    let reviewers: [String]
    let approversOnRecord: [String]
    let approvalQuorum: Int?
    let dualControlThreshold: Int?
    let dualControlTotalApprovers: Int?
    let escalationRole: String?
    let rawPayload: String

    var requestedAtText: String {
        guard let requestedAt else { return "Unknown" }
        return requestedAt.formatted(date: .abbreviated, time: .shortened)
    }

    var kindTitle: String {
        kind.title
    }

    var requiresSecondApprover: Bool {
        kind == .dualControl && (dualControlThreshold ?? 0) > 1
    }

    var controlDescriptor: HitlControlDescriptor {
        switch kind {
        case .question:
            return .answer(prompt: "Answer…", submitTitle: "Send")
        case .approval, .dualControl:
            return .buttons([
                HitlActionDescriptor(title: "Approve", action: .approve, isPrimary: true),
                HitlActionDescriptor(title: "Deny", action: .deny, isPrimary: false)
            ])
        case .escalation:
            return .buttons([
                HitlActionDescriptor(title: "Escalate further", action: .escalateFurther, isPrimary: true),
                HitlActionDescriptor(title: "Resolve", action: .resolve, isPrimary: false)
            ])
        }
    }

    func responsePayload(
        for action: HitlResponseAction,
        reviewer: String?
    ) -> HitlResponsePayload {
        switch action {
        case .answer(let answer):
            return HitlResponsePayload(
                requestID: requestID,
                answer: answer,
                approved: nil,
                accepted: nil,
                reviewer: reviewer,
                reason: nil
            )
        case .approve:
            return HitlResponsePayload(
                requestID: requestID,
                answer: nil,
                approved: true,
                accepted: nil,
                reviewer: reviewer,
                reason: nil
            )
        case .deny:
            return HitlResponsePayload(
                requestID: requestID,
                answer: nil,
                approved: false,
                accepted: nil,
                reviewer: reviewer,
                reason: nil
            )
        case .escalateFurther:
            return HitlResponsePayload(
                requestID: requestID,
                answer: nil,
                approved: nil,
                accepted: true,
                reviewer: reviewer,
                reason: "Escalated further from the IDE HITL inbox."
            )
        case .resolve:
            // The current Harn escalation wait path only unblocks on
            // `accepted: true`, so "Resolve" maps to an accepted response
            // with a resolution reason instead of leaving the VM blocked.
            return HitlResponsePayload(
                requestID: requestID,
                answer: nil,
                approved: nil,
                accepted: true,
                reviewer: reviewer,
                reason: "Resolved from the IDE HITL inbox."
            )
        }
    }
}

struct HitlPendingDecoder {
    enum DecoderError: LocalizedError {
        case invalidNotificationPayload

        var errorDescription: String? {
            switch self {
            case .invalidNotificationPayload:
                return String(localized: "Invalid HITL notification payload.")
            }
        }
    }

    static func decodeNDJSON(
        _ text: String,
        agentLabel: String = "BURIN Agent"
    ) throws -> [HitlRequestSummary] {
        let decoder = JSONDecoder()
        return try text
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { line in
                let envelope = try decoder.decode(HitlRequestEnvelope.self, from: Data(line.utf8))
                return envelope.summary(agentLabel: agentLabel)
            }
    }

    static func decodeNotification(
        _ payload: ACPValue?,
        agentLabel: String = "BURIN Agent"
    ) throws -> HitlRequestSummary {
        guard
            let payload,
            let jsonObject = payload.jsonObject,
            JSONSerialization.isValidJSONObject(jsonObject)
        else {
            throw DecoderError.invalidNotificationPayload
        }

        let data = try JSONSerialization.data(withJSONObject: jsonObject)
        let envelope = try JSONDecoder().decode(HitlRequestEnvelope.self, from: data)
        return envelope.summary(agentLabel: agentLabel)
    }
}

private struct HitlRequestEnvelope: Decodable {
    let requestID: String
    let kind: HitlRequestKind
    let traceID: String
    let requestedAt: String
    let payload: HitlJSONValue

    enum CodingKeys: String, SnakeCaseCodingKey { case requestID, kind, traceID, requestedAt, payload }

    func summary(agentLabel: String) -> HitlRequestSummary {
        let date = ISO8601DateFormatter().date(from: requestedAt)
        let parsedPayload = ParsedHitlPayload(kind: kind, payload: payload)
        return HitlRequestSummary(
            id: requestID,
            requestID: requestID,
            traceID: traceID,
            kind: kind,
            agentLabel: agentLabel,
            title: parsedPayload.title,
            context: parsedPayload.context,
            requestedAt: date,
            reviewers: parsedPayload.reviewers,
            approversOnRecord: [],
            approvalQuorum: parsedPayload.approvalQuorum,
            dualControlThreshold: parsedPayload.dualControlThreshold,
            dualControlTotalApprovers: parsedPayload.dualControlTotalApprovers,
            escalationRole: parsedPayload.escalationRole,
            rawPayload: payload.prettyPrinted
        )
    }
}

private struct ParsedHitlPayload {
    let title: String
    let context: String?
    let reviewers: [String]
    let approvalQuorum: Int?
    let dualControlThreshold: Int?
    let dualControlTotalApprovers: Int?
    let escalationRole: String?

    init(kind: HitlRequestKind, payload: HitlJSONValue) {
        switch kind {
        case .question:
            title = payload["prompt"]?.stringValue ?? "Question"
            let defaultSummary = payload["default"]?.renderedSummary
            let schemaSummary = payload["schema"]?.renderedSummary
            let joinedContext = [schemaSummary.map { "Schema: \($0)" }, defaultSummary.map { "Default: \($0)" }]
                .compactMap { $0 }
                .metadataJoined()
            context = joinedContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : joinedContext
            reviewers = []
            approvalQuorum = nil
            dualControlThreshold = nil
            dualControlTotalApprovers = nil
            escalationRole = nil
        case .approval:
            title = payload["action"]?.stringValue ?? "Approval requested"
            context = payload["detail"]?.renderedSummary
            reviewers = payload["reviewers"]?.stringArray ?? []
            approvalQuorum = payload["quorum"]?.intValue
            dualControlThreshold = nil
            dualControlTotalApprovers = nil
            escalationRole = nil
        case .dualControl:
            title = payload["action"]?.stringValue ?? "Dual-control approval"
            let threshold = payload["n"]?.intValue
            let totalApprovers = payload["m"]?.intValue
            if let threshold, let totalApprovers {
                context = "\(threshold)-of-\(totalApprovers) approval required"
            } else {
                context = "Multiple approvers required"
            }
            reviewers = payload["approvers"]?.stringArray ?? []
            approvalQuorum = nil
            dualControlThreshold = threshold
            dualControlTotalApprovers = totalApprovers
            escalationRole = nil
        case .escalation:
            let role = payload["role"]?.stringValue ?? "higher trust"
            title = payload["reason"]?.stringValue ?? "Escalation requested"
            context = "Escalate to \(role)"
            reviewers = []
            approvalQuorum = nil
            dualControlThreshold = nil
            dualControlTotalApprovers = nil
            escalationRole = role
        }
    }
}

private indirect enum HitlJSONValue: Codable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: HitlJSONValue])
    case array([HitlJSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([String: HitlJSONValue].self) {
            self = .object(value)
        } else if let value = try? container.decode([HitlJSONValue].self) {
            self = .array(value)
        } else {
            throw DecodingError.typeMismatch(
                HitlJSONValue.self,
                .init(codingPath: decoder.codingPath, debugDescription: "Unsupported JSON payload")
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):
            try container.encode(value)
        case .number(let value):
            try container.encode(value)
        case .bool(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .null:
            try container.encodeNil()
        }
    }

    subscript(key: String) -> HitlJSONValue? {
        guard case .object(let object) = self else { return nil }
        return object[key]
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        if case .number(let value) = self { return Int(value) }
        return nil
    }

    var stringArray: [String]? {
        guard case .array(let values) = self else { return nil }
        return values.compactMap(\.stringValue)
    }

    var renderedSummary: String? {
        switch self {
        case .string(let value):
            return value
        case .number(let value):
            if value.rounded() == value {
                return String(Int(value))
            }
            return String(value)
        case .bool(let value):
            return value ? "true" : "false"
        case .null:
            return nil
        case .array, .object:
            return prettyPrinted
        }
    }

    var prettyPrinted: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard
            let data = try? encoder.encode(self),
            let text = String(data: data, encoding: .utf8)
        else {
            return String(describing: self)
        }
        return text
    }
}

private extension ACPValue {
    var jsonObject: Any? {
        switch self {
        case .string(let value):
            return value
        case .int(let value):
            return value
        case .double(let value):
            return value
        case .bool(let value):
            return value
        case .null:
            return NSNull()
        case .array(let values):
            return values.compactMap(\.jsonObject)
        case .object(let values):
            return values.compactMapValues(\.jsonObject)
        }
    }
}
