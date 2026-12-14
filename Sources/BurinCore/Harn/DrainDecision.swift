//
//  DrainDecision.swift
//  BurinCore
//
//  Canonical Swift wire shape for the `drain_decision` transcript
//  event. Harn owns the source-of-truth lifecycle vocabulary; these
//  Codable definitions mirror the harn-vm serde keys.
//

import Foundation

/// What the drain agent decided to do with a single unsettled item.
/// Mirrors `harn-vm::DrainDecisionAction` (snake_case on the wire).
public enum DrainDecisionAction: String, Codable, Sendable, Equatable, CaseIterable {
    /// Resume the suspended subagent / queued trigger.
    case resume
    /// Cancel the item — drop it, don't re-spawn.
    case cancel
    /// Hand the item off to a different agent.
    case handoff
    /// Acknowledge the item but take no further action.
    case acknowledge
    /// Defer the item to a later drain window.
    case deferItem = "defer"
    /// Wait — drain agent yields and re-evaluates later.
    case wait
    /// Keep draining this item inside the current settlement pass.
    case drain
    /// Finalize the item without further intervention.
    case finalize
}

/// Why the drain agent saw this item — the kind of unsettled state it
/// represents. Mirrors `harn-vm::DrainDecisionItemCategory`.
public enum DrainDecisionItemCategory: String, Codable, Sendable, Equatable, CaseIterable {
    case suspendedSubagent = "suspended_subagent"
    case queuedTrigger = "queued_trigger"
    case partialHandoff = "partial_handoff"
    case inFlightLlmCall = "in_flight_llm_call"
    case poolPendingTask = "pool_pending_task"
}

/// One item the drain agent was deliberating over. Identifies the
/// thing (`id`), characterizes it (`category`), and offers a short
/// human-readable summary the inspector renders.
public struct DrainDecisionItem: Codable, Equatable, Sendable {
    public var category: DrainDecisionItemCategory
    public var id: String
    public var summary: String

    public init(category: DrainDecisionItemCategory, id: String, summary: String) {
        self.category = category
        self.id = id
        self.summary = summary
    }
}

/// Signed timestamp attached to `drain.decision` audit rows, written as
/// either `signed_at.at` or `value`. Decode both so one UI model can render
/// either shape.
public struct DrainDecisionSignedTimestamp: Codable, Equatable, Sendable {
    public var value: String
    public var signature: String?
    public var keyId: String?
    public var signatureVerified: Bool?

    public init(
        value: String,
        signature: String? = nil,
        keyId: String? = nil,
        signatureVerified: Bool? = nil
    ) {
        self.value = value
        self.signature = signature
        self.keyId = keyId
        self.signatureVerified = signatureVerified
    }

    enum CodingKeys: String, CodingKey {
        case value
        case at
        case signature
        case keyId
        case keyID = "key_id"
        case signatureVerified
        case signatureVerifiedSnake = "signature_verified"
        case verified
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        value = try container.decodeIfPresent(String.self, forKey: .value)
            ?? container.decode(String.self, forKey: .at)
        signature = try container.decodeIfPresent(String.self, forKey: .signature)
        keyId = try container.decodeIfPresent(String.self, forKey: .keyID)
            ?? container.decodeIfPresent(String.self, forKey: .keyId)
        signatureVerified = try container.decodeIfPresent(Bool.self, forKey: .signatureVerifiedSnake)
            ?? container.decodeIfPresent(Bool.self, forKey: .signatureVerified)
            ?? container.decodeIfPresent(Bool.self, forKey: .verified)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(value, forKey: .value)
        try container.encodeIfPresent(signature, forKey: .signature)
        try container.encodeIfPresent(keyId, forKey: .keyID)
        try container.encodeIfPresent(signatureVerified, forKey: .signatureVerifiedSnake)
    }
}

/// One drain decision the settlement agent committed to. Emitted on
/// the lifecycle audit stream and rendered as a transcript card plus
/// a drain inspector entry.
///
/// Fields mirror `harn-vm/src/llm/helpers/transcript.rs::DrainDecision`
/// — `pipeline_id`, `item`, `action`, `reason`, `decided_at_turn`,
/// `settlement_agent_session_id`. Wire keys are snake_case.
public struct DrainDecision: Codable, Equatable, Sendable {
    public var pipelineId: String
    public var item: DrainDecisionItem
    public var action: DrainDecisionAction
    public var reason: String
    public var decidedAtTurn: Int64
    public var settlementAgentSessionId: String
    public var signedAt: DrainDecisionSignedTimestamp?
    public var auditEventId: String?

    public init(
        pipelineId: String,
        item: DrainDecisionItem,
        action: DrainDecisionAction,
        reason: String,
        decidedAtTurn: Int64,
        settlementAgentSessionId: String,
        signedAt: DrainDecisionSignedTimestamp? = nil,
        auditEventId: String? = nil
    ) {
        self.pipelineId = pipelineId
        self.item = item
        self.action = action
        self.reason = reason
        self.decidedAtTurn = decidedAtTurn
        self.settlementAgentSessionId = settlementAgentSessionId
        self.signedAt = signedAt
        self.auditEventId = auditEventId
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case pipelineId, item, action, reason, decidedAtTurn, settlementAgentSessionId, signedAt, decidedAt,
            auditEventId
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pipelineId = try container.decode(String.self, forKey: .pipelineId)
        item = try container.decode(DrainDecisionItem.self, forKey: .item)
        action = try container.decode(DrainDecisionAction.self, forKey: .action)
        reason = try container.decode(String.self, forKey: .reason)
        decidedAtTurn = try container.decode(Int64.self, forKey: .decidedAtTurn)
        settlementAgentSessionId = try container.decode(String.self, forKey: .settlementAgentSessionId)
        signedAt = try container.decodeIfPresent(DrainDecisionSignedTimestamp.self, forKey: .signedAt)
            ?? container.decodeIfPresent(DrainDecisionSignedTimestamp.self, forKey: .decidedAt)
        auditEventId = try container.decodeIfPresent(String.self, forKey: .auditEventId)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(pipelineId, forKey: .pipelineId)
        try container.encode(item, forKey: .item)
        try container.encode(action, forKey: .action)
        try container.encode(reason, forKey: .reason)
        try container.encode(decidedAtTurn, forKey: .decidedAtTurn)
        try container.encode(settlementAgentSessionId, forKey: .settlementAgentSessionId)
        try container.encodeIfPresent(signedAt, forKey: .signedAt)
        try container.encodeIfPresent(auditEventId, forKey: .auditEventId)
    }
}

// MARK: - session/update decoding

public extension DrainDecision {
    /// Decode a `drain_decision` session/update envelope. Accepts the
    /// decision at the merged envelope root, under `decision`,
    /// `content`, or `_meta.harn.decision` to absorb wire-shape drift
    /// while the settlement-agent epic finalizes canonical routing.
    static func decode(fromSessionUpdate envelope: [String: ACPValue]) -> DrainDecision? {
        let keys = ["decision", "drain", "drainDecision", "drain_decision"]
        let candidate = drainDecisionCandidate(envelope: envelope, keys: keys)
        guard var jsonObject = candidate.jsonObject as? [String: Any] else {
            return nil
        }
        drainDecorateDecisionCandidate(&jsonObject, envelope: envelope)
        guard JSONSerialization.isValidJSONObject(jsonObject),
              let data = try? JSONSerialization.data(withJSONObject: jsonObject)
        else {
            return nil
        }
        return try? JSONDecoder().decode(DrainDecision.self, from: data)
    }
}

private func drainDecisionCandidate(
    envelope: [String: ACPValue],
    keys: [String]
) -> ACPValue {
    let rootMeta = envelope["_meta"]?.objectValue
    let harnMeta = rootMeta?["harn"]?.objectValue
    if let hit = drainFirstValue(in: harnMeta, keys: keys) { return hit }
    if let hit = drainFirstValue(in: rootMeta, keys: keys) { return hit }
    if let hit = drainFirstValue(in: envelope, keys: keys) { return hit }
    if let content = envelope["content"]?.objectValue,
       let hit = drainFirstValue(in: content, keys: keys) {
        return hit
    }
    if let bare = envelope["content"] { return bare }
    return .object(envelope)
}

private func drainDecorateDecisionCandidate(
    _ object: inout [String: Any],
    envelope: [String: ACPValue]
) {
    let rootMeta = envelope["_meta"]?.objectValue
    let harnMeta = rootMeta?["harn"]?.objectValue
    let content = envelope["content"]?.objectValue
    let sources = [harnMeta, rootMeta, content, envelope]
    if object["signed_at"] == nil,
       let signedAt = drainFirstValue(
        in: sources,
        keys: ["signed_at", "signedAt", "decided_at", "decidedAt"]
       )?.jsonObject {
        object["signed_at"] = signedAt
    }
    if object["audit_event_id"] == nil,
       let auditEventId = drainFirstString(
        in: sources,
        keys: ["audit_event_id", "auditEventId", "event_id", "eventId"]
       ) {
        object["audit_event_id"] = auditEventId
    }
}

private func drainFirstValue(
    in object: [String: ACPValue]?,
    keys: [String]
) -> ACPValue? {
    guard let object else { return nil }
    for key in keys {
        if let value = object[key] {
            return value
        }
    }
    return nil
}

private func drainFirstValue(
    in objects: [[String: ACPValue]?],
    keys: [String]
) -> ACPValue? {
    for object in objects {
        if let value = drainFirstValue(in: object, keys: keys) {
            return value
        }
    }
    return nil
}

private func drainFirstString(
    in objects: [[String: ACPValue]?],
    keys: [String]
) -> String? {
    guard let value = drainFirstValue(in: objects, keys: keys)?.stringValue else {
        return nil
    }
    return value.isEmpty ? nil : value
}
