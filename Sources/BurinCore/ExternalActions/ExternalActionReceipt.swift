//
//  ExternalActionReceipt.swift
//  BurinCore
//
//  Burin product envelopes over Harn's generated, value-free activity DTOs.
//

import Foundation

public enum ExternalActionLedgerError: Error, LocalizedError {
    case invalidInput(String)
    case database(String)

    public var errorDescription: String? {
        switch self {
        case .invalidInput(let detail): return detail
        case .database(let detail): return "activity history failed: \(detail)"
        }
    }
}

// Source-compatible names for the generated contract. These are aliases, not
// host-owned wire models: Harn remains the only semantic owner.
public typealias ExternalActionActivityActor = HarnExternalActionActor
public typealias ExternalActionActivityRequester = HarnExternalActionRequester
public typealias ExternalActionActivityPolicyEvaluation = HarnExternalActionPolicyEvaluation
public typealias ExternalActionActivityDecision = HarnExternalActionDecision
public typealias ExternalActionActivityAuthorization = HarnExternalActionAuthorizationRecord
public typealias ExternalActionActivityDisclosure = HarnExternalActionDisclosureReceipt
public typealias ExternalActionActivityDispatch = HarnExternalActionDispatchRecord
public typealias ExternalActionActivityReconciliation = HarnExternalActionReconciliationRecord
public typealias ExternalActionDisclosureSource = HarnExternalActionDisclosureSource
public typealias ExternalActionReceiptOutcome = HarnExternalActionOutcome
public typealias ExternalActionReceiptStatus = HarnExternalActionReceiptStatus
public typealias ExternalActionReceiptError = HarnExternalActionError
public typealias ExternalActionReceiptReconciliation = HarnExternalActionReceiptReconciliation
public typealias ExternalActionRetryLink = HarnExternalActionRetryLink
public typealias ExternalActionReceiptRecord = HarnExternalActionReceipt
public typealias ExternalActionActivityRecord = HarnExternalActionActivityRecord

public struct ExternalActionRecordRequest: Codable, Equatable, Sendable {
    public let activity: HarnExternalActionActivityRecord

    public init(activity: HarnExternalActionActivityRecord) {
        self.activity = activity
    }
}

/// One product activity row. Its two payloads are generated Harn contracts;
/// Burin owns only local persistence and presentation.
public enum ActivityEntry: Codable, Equatable, Sendable {
    case externalAction(HarnExternalActionActivityRecord)
    case toolPermission(HarnToolPermissionActivityRecord)

    private enum KindKey: String, CodingKey { case kind }

    public init(from decoder: Decoder) throws {
        let kind = try decoder.container(keyedBy: KindKey.self).decode(HarnActivityKind.self, forKey: .kind)
        switch kind {
        case .externalAction:
            self = .externalAction(try HarnExternalActionActivityRecord(from: decoder))
        case .toolPermission:
            self = .toolPermission(try HarnToolPermissionActivityRecord(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .externalAction(let activity): try activity.encode(to: encoder)
        case .toolPermission(let activity): try activity.encode(to: encoder)
        }
    }
}

public struct ActivityLedgerView: Codable, Equatable, Sendable {
    public let schema: String
    public let entries: [ActivityEntry]

    public init(schema: String = "burin.activity.v1", entries: [ActivityEntry]) {
        self.schema = schema
        self.entries = entries
    }
}

public typealias ExternalActionLedgerView = ActivityLedgerView

public struct ExternalActionSpendTotal: Codable, Equatable, Sendable {
    public let currency: String
    public let amountMinor: Int64
    public let confirmedActions: Int64

    public init(currency: String, amountMinor: Int64, confirmedActions: Int64) {
        self.currency = currency
        self.amountMinor = amountMinor
        self.confirmedActions = confirmedActions
    }
}

public struct ExternalActionSpendSummary: Codable, Equatable, Sendable {
    public let schema: String
    public let sinceMs: Int64
    public let totals: [ExternalActionSpendTotal]

    public init(schema: String, sinceMs: Int64, totals: [ExternalActionSpendTotal]) {
        self.schema = schema
        self.sinceMs = sinceMs
        self.totals = totals
    }
}

/// Decode the Harn record at Burin's host boundary after rejecting every
/// field that is not in the generated value-free contract. Swift's synthesized
/// `Decodable` ignores unknown keys, so this preflight is a security boundary,
/// not a second semantic model.
func decodeExternalActionRecordRequest(from data: Data) throws -> ExternalActionRecordRequest {
    let value = try JSONSerialization.jsonObject(with: data)
    let root = try object(value, named: "record request")
    try rejectUnknown(root, allowed: ["activity"], named: "record request")
    guard let activity = root["activity"] else {
        throw ExternalActionLedgerError.invalidInput("activity is required")
    }
    try validateExternalActionShape(activity)
    return try JSONDecoder().decode(ExternalActionRecordRequest.self, from: data)
}

/// Decode Harn's value-free permission evidence without letting Swift's
/// unknown-key tolerance erase an embedded grant token or protected value.
func decodeToolPermissionActivity(from data: Data) throws -> HarnToolPermissionActivityRecord {
    let value = try JSONSerialization.jsonObject(with: data)
    let activity = try object(value, named: "permission activity")
    try rejectUnknown(activity, allowed: [
        "schema", "kind", "id", "request_id", "tool_name", "scope", "outcome",
        "decider", "policy_evaluations", "grant", "requester", "occurred_at_ms"
    ], named: "permission activity")
    try requiredObject(activity, key: "scope", named: "permission scope") {
        try rejectUnknown(
            $0,
            allowed: ["tool_kind", "side_effect", "capabilities"],
            named: "permission scope"
        )
    }
    try objectArray(activity, key: "policy_evaluations", named: "permission policy evaluations") {
        try rejectUnknown(
            $0,
            allowed: ["layer", "outcome", "rule_id", "risk_labels"],
            named: "permission policy evaluation"
        )
    }
    try optionalObject(activity, key: "grant", named: "permission grant evidence") {
        try rejectUnknown(
            $0,
            allowed: ["scope", "expires", "reusable"],
            named: "permission grant evidence"
        )
    }
    try requiredObject(activity, key: "requester", named: "permission requester") {
        try rejectUnknown(
            $0,
            allowed: ["session_id", "agent_id", "model_provider", "model_id"],
            named: "permission requester"
        )
    }
    return try JSONDecoder().decode(HarnToolPermissionActivityRecord.self, from: data)
}

private func validateExternalActionShape(_ value: Any) throws {
    let activity = try object(value, named: "activity")
    try rejectUnknown(activity, allowed: [
        "schema", "kind", "id", "action_id", "effect_fingerprint", "intent_fingerprint", "provider",
        "capability", "operation", "environment", "summary", "external_spend", "status",
        "updated_at_ms", "requester", "policy_evaluations", "decision", "authorization",
        "disclosure", "dispatch", "reconciliation", "receipt", "retry"
    ], named: "activity")
    try optionalObject(activity, key: "external_spend", named: "external_spend") {
        try rejectUnknown($0, allowed: ["currency", "amount_minor"], named: "money")
    }
    try requiredObject(activity, key: "requester", named: "requester", validate: requesterShape)
    try objectArray(activity, key: "policy_evaluations", named: "policy_evaluations") {
        try rejectUnknown($0, allowed: ["layer", "outcome", "reason_code", "policy_id"], named: "policy evaluation")
    }
    try optionalObject(activity, key: "decision", named: "decision", validate: decisionShape)
    try optionalObject(activity, key: "authorization", named: "authorization") {
        try rejectUnknown(
            $0,
            allowed: ["method", "authentication_assurance", "issued_at_ms", "expires_at_ms"],
            named: "authorization"
        )
    }
    try optionalObject(activity, key: "disclosure", named: "disclosure", validate: disclosureShape)
    try requiredObject(activity, key: "dispatch", named: "dispatch") {
        try rejectUnknown($0, allowed: ["attempted", "adapter_id"], named: "dispatch")
    }
    try optionalObject(activity, key: "reconciliation", named: "reconciliation") {
        try rejectUnknown(
            $0,
            allowed: ["attempted", "status", "attempt_id", "previous_receipt_id"],
            named: "reconciliation"
        )
    }
    try optionalObject(activity, key: "receipt", named: "receipt", validate: receiptShape)
    try optionalObject(activity, key: "retry", named: "activity retry", validate: retryShape)
}

private func requesterShape(_ requester: [String: Any]) throws {
    try rejectUnknown(
        requester,
        allowed: ["actor", "agent_id", "model_provider", "model_id", "session_id", "run_id"],
        named: "requester"
    )
    try requiredObject(requester, key: "actor", named: "requester.actor") {
        try rejectUnknown($0, allowed: ["kind", "id"], named: "actor")
    }
}

private func decisionShape(_ decision: [String: Any]) throws {
    try rejectUnknown(
        decision,
        allowed: ["outcome", "decider", "decided_at_ms", "reason_code", "actor"],
        named: "decision"
    )
    try optionalObject(decision, key: "actor", named: "decision.actor") {
        try rejectUnknown($0, allowed: ["kind", "id"], named: "actor")
    }
}

private func disclosureShape(_ disclosure: [String: Any]) throws {
    try rejectUnknown(
        disclosure,
        allowed: ["recipient", "purpose", "field_classes", "source", "authentication_assurance"],
        named: "disclosure"
    )
}

private func receiptShape(_ receipt: [String: Any]) throws {
    try rejectUnknown(receipt, allowed: [
        "schema", "id", "action_id", "effect_fingerprint", "intent_fingerprint", "idempotency_key", "provider",
        "capability", "operation", "environment", "adapter_id", "outcome", "status",
        "next_action", "dispatch_attempted", "recorded_at_ms", "provider_action_id",
        "evidence_refs", "error", "reconciliation", "disclosure", "retry"
    ], named: "receipt")
    try optionalObject(receipt, key: "error", named: "receipt.error") {
        try rejectUnknown($0, allowed: ["kind", "code", "message", "retryable"], named: "receipt error")
    }
    try optionalObject(receipt, key: "reconciliation", named: "receipt.reconciliation") {
        try rejectUnknown($0, allowed: ["attempt_id", "previous_receipt_id"], named: "receipt reconciliation")
    }
    try optionalObject(receipt, key: "disclosure", named: "receipt.disclosure", validate: disclosureShape)
    try optionalObject(receipt, key: "retry", named: "receipt.retry", validate: retryShape)
}

private func retryShape(_ retry: [String: Any]) throws {
    try rejectUnknown(
        retry,
        allowed: ["schema", "previous_action_id", "previous_receipt_id"],
        named: "retry"
    )
}

private func object(_ value: Any, named name: String) throws -> [String: Any] {
    guard let object = value as? [String: Any] else {
        throw ExternalActionLedgerError.invalidInput("\(name) must be an object")
    }
    return object
}

private func rejectUnknown(_ object: [String: Any], allowed: Set<String>, named name: String) throws {
    if let key = object.keys.first(where: { !allowed.contains($0) }) {
        throw ExternalActionLedgerError.invalidInput("\(name) contains unknown field `\(key)`")
    }
}

private func requiredObject(
    _ parent: [String: Any],
    key: String,
    named name: String,
    validate: ([String: Any]) throws -> Void
) throws {
    guard let value = parent[key] else {
        throw ExternalActionLedgerError.invalidInput("\(name) is required")
    }
    try validate(object(value, named: name))
}

private func optionalObject(
    _ parent: [String: Any],
    key: String,
    named name: String,
    validate: ([String: Any]) throws -> Void
) throws {
    guard let value = parent[key], !(value is NSNull) else { return }
    try validate(object(value, named: name))
}

private func objectArray(
    _ parent: [String: Any],
    key: String,
    named name: String,
    validate: ([String: Any]) throws -> Void
) throws {
    guard let values = parent[key] as? [Any] else {
        throw ExternalActionLedgerError.invalidInput("\(name) must be an array")
    }
    for value in values { try validate(object(value, named: name)) }
}
