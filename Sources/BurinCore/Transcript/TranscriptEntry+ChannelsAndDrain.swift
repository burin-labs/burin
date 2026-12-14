//
//  TranscriptEntry+ChannelsAndDrain.swift
//  BurinCore
//
//  Append-only audit entries for channel receipts and settlement-agent
//  drain decisions. They are siblings to the main `TranscriptEntry`
//  types defined in `TranscriptEntry.swift` but live here so the core
//  transcript model stays compact.
//

import Foundation

// MARK: - Channel events (B-08, harn#1870)

/// One `channel.emit(...)` audit row surfaced into the transcript. The
/// entry is append-only — each emit is a distinct row keyed by Harn's
/// `event_id`. Renderers (IDE inline card, `/channels` view) decode the
/// envelope from `payload` at render time so unknown payload shapes
/// pass through without forcing a schema upgrade here.
public struct ChannelEmitEntry: Sendable, Equatable {
    public let eventId: String
    /// Resolved canonical name (`foo.bar` after any namespace alias).
    public var nameResolved: String
    public var topic: String
    public var scope: String
    public var scopeId: String
    public var payloadHash: String
    public var payload: ACPValue
    public var emittedBy: String
    public var emittedAtISO: String
    public var pipelineId: String?
    public var sessionId: String?
    public var tenantId: String?
    public var spanId: UInt64?
    /// Whether the emit was newly persisted (`true`) or coalesced with an
    /// existing receipt (`false`). Lets renderers de-emphasize duplicates.
    public var inserted: Bool
    public var signature: String?
    public var keyId: String?
    public let createdAt: Date

    public init(
        eventId: String,
        nameResolved: String,
        topic: String,
        scope: String,
        scopeId: String,
        payloadHash: String,
        payload: ACPValue,
        emittedBy: String,
        emittedAtISO: String,
        pipelineId: String? = nil,
        sessionId: String? = nil,
        tenantId: String? = nil,
        spanId: UInt64? = nil,
        inserted: Bool = true,
        signature: String? = nil,
        keyId: String? = nil,
        createdAt: Date = Date()
    ) {
        self.eventId = eventId
        self.nameResolved = nameResolved
        self.topic = topic
        self.scope = scope
        self.scopeId = scopeId
        self.payloadHash = payloadHash
        self.payload = payload
        self.emittedBy = emittedBy
        self.emittedAtISO = emittedAtISO
        self.pipelineId = pipelineId
        self.sessionId = sessionId
        self.tenantId = tenantId
        self.spanId = spanId
        self.inserted = inserted
        self.signature = signature
        self.keyId = keyId
        self.createdAt = createdAt
    }
}

/// One `channel.match` audit row — a registered binding fired in
/// response to a prior `channel.emit`. Identified by the `(eventId,
/// triggerId, bindingKey)` triple so the same emit fanning out to N
/// bindings produces N rows.
public struct ChannelMatchEntry: Sendable, Equatable {
    public let eventId: String
    public var triggerId: String
    public var bindingKey: String
    public var nameResolved: String
    public var scope: String
    public var scopeId: String
    public var matchedInSessionId: String?
    public var matchedAtISO: String
    public var handlerKind: String
    public var handlerResultKind: String
    public var handlerResultDetail: String?
    /// CH-07 batch info when the binding accumulated events before
    /// dispatching. `nil` for fan-out-1 deliveries.
    public var batchKey: String?
    public var batchSize: Int?
    public var batchWindowMs: Int?
    public var batchEventIds: [String]
    public var spanId: UInt64?
    public var signature: String?
    public var keyId: String?
    public let createdAt: Date

    // swiftlint:disable:next function_default_parameter_at_end
    public init(
        eventId: String,
        triggerId: String,
        bindingKey: String,
        nameResolved: String,
        scope: String,
        scopeId: String,
        matchedInSessionId: String? = nil,
        matchedAtISO: String,
        handlerKind: String,
        handlerResultKind: String,
        handlerResultDetail: String? = nil,
        batchKey: String? = nil,
        batchSize: Int? = nil,
        batchWindowMs: Int? = nil,
        batchEventIds: [String] = [],
        spanId: UInt64? = nil,
        signature: String? = nil,
        keyId: String? = nil,
        createdAt: Date = Date()
    ) {
        self.eventId = eventId
        self.triggerId = triggerId
        self.bindingKey = bindingKey
        self.nameResolved = nameResolved
        self.scope = scope
        self.scopeId = scopeId
        self.matchedInSessionId = matchedInSessionId
        self.matchedAtISO = matchedAtISO
        self.handlerKind = handlerKind
        self.handlerResultKind = handlerResultKind
        self.handlerResultDetail = handlerResultDetail
        self.batchKey = batchKey
        self.batchSize = batchSize
        self.batchWindowMs = batchWindowMs
        self.batchEventIds = batchEventIds
        self.spanId = spanId
        self.signature = signature
        self.keyId = keyId
        self.createdAt = createdAt
    }
}

// MARK: - Drain decisions

/// One settlement-agent decision on a single unsettled item, surfaced
/// into the transcript so operators can audit / override. Append-only.
public struct DrainDecisionEntry: Sendable, Equatable {
    public enum Action: String, Codable, Sendable, Equatable, CaseIterable {
        case resume
        case cancel
        case handoff
        case acknowledge
        case deferItem = "defer"
        case wait
        case drain
        case finalize

        /// True when an operator can flip this decision before the
        /// settlement agent acts on it. Cancel + handoff lose the
        /// underlying state, so they're treated as final.
        public var isOverridable: Bool {
            switch self {
            case .resume, .deferItem, .wait, .drain, .acknowledge, .finalize: return true
            case .cancel, .handoff: return false
            }
        }

        /// True for actions where the runtime can usually submit a
        /// compensating settlement request after the action was applied.
        public var isUndoable: Bool {
            switch self {
            case .cancel, .deferItem, .acknowledge: return true
            case .resume, .handoff, .wait, .drain, .finalize: return false
            }
        }
    }

    public enum ItemCategory: String, Codable, Sendable, Equatable, CaseIterable {
        case suspendedSubagent = "suspended_subagent"
        case queuedTrigger = "queued_trigger"
        case partialHandoff = "partial_handoff"
        case inFlightLlmCall = "in_flight_llm_call"
        case poolPendingTask = "pool_pending_task"
    }

    public var pipelineId: String
    public var itemCategory: ItemCategory
    public var itemId: String
    public var itemSummary: String
    public var action: Action
    public var reason: String
    public var decidedAtTurn: Int64
    public var settlementAgentSessionId: String
    public var signedAtISO: String?
    public var signature: String?
    public var keyId: String?
    public var signatureVerified: Bool?
    public var auditEventId: String?
    public let createdAt: Date

    public init(
        pipelineId: String,
        itemCategory: ItemCategory,
        itemId: String,
        itemSummary: String,
        action: Action,
        reason: String,
        decidedAtTurn: Int64,
        settlementAgentSessionId: String,
        signedAtISO: String? = nil,
        signature: String? = nil,
        keyId: String? = nil,
        signatureVerified: Bool? = nil,
        auditEventId: String? = nil,
        createdAt: Date = Date()
    ) {
        self.pipelineId = pipelineId
        self.itemCategory = itemCategory
        self.itemId = itemId
        self.itemSummary = itemSummary
        self.action = action
        self.reason = reason
        self.decidedAtTurn = decidedAtTurn
        self.settlementAgentSessionId = settlementAgentSessionId
        self.signedAtISO = signedAtISO
        self.signature = signature
        self.keyId = keyId
        self.signatureVerified = signatureVerified
        self.auditEventId = auditEventId
        self.createdAt = createdAt
    }
}
