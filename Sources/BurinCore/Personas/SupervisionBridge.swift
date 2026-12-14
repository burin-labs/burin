//
//  SupervisionBridge.swift
//  BurinCore
//
//  Wire types for the universal captain ↔ Harn supervision bridge
//  contract. See `docs/captains/01-bridge-contract.md`.
//

import Foundation

public enum SupervisionBridge {
    public static let schemaVersion: Int = 1
    public static let updateMethod = "persona/update"
}

/// Discriminator that lets every surface render the same payload
/// shapes across captain kinds. Adding a new variant is a v1 spec
/// change — the renderer falls back to `.other` for unknown values so
/// customer-authored personas with future kinds keep working.
public enum SupervisionUpdateKind: String, Codable, Sendable, CaseIterable {
    case control
    case feedback
    case approval
    case handoff
    case checkpoint
    case queuePosition = "queue_position"
    case repairWorkerStatus = "repair_worker_status"
    case receipt
}

public enum SupervisionControlAction: String, Codable, Sendable, CaseIterable {
    case pause
    case resume
    case stop
    case disable
    case drain
    case start
}

public enum SupervisionFeedbackKind: String, Codable, Sendable, CaseIterable {
    case feedback
    case hypothesis
    case clarification
}

public enum SupervisionApprovalDecision: String, Codable, Sendable, CaseIterable {
    case pending
    case approved
    case rejected
    case escalated
}

public enum SupervisionApprovalSideEffectClass: String, Codable, Sendable, CaseIterable {
    case forcePush = "force_push"
    case adminMerge = "admin_merge"
    case semanticRepair = "semantic_repair"
    case releaseTag = "release_tag"
    case branchDelete = "branch_delete"
    case externalAPI = "external_api"
    case other
}

public enum SupervisionHandoffStatus: String, Codable, Sendable, CaseIterable {
    case open
    case accepted
    case resolved
    case declined
    case expired
}

public enum SupervisionCheckpointAction: String, Codable, Sendable, CaseIterable {
    case create
    case restore
    case restoreAcked = "restore_acked"
}

public enum SupervisionRepairWorkerLifecycle: String, Codable, Sendable, CaseIterable {
    case provisioning
    case running
    case succeeded
    case failed
    case cancelled
}

/// Identifies a persona instance plus the discriminator pair every
/// surface dispatches on. `personaKind` is sourced from the manifest
/// (`config.kind` → `manifest.kind` → canonical form of `module_ref`)
/// so customer-authored captains land here without manifest edits.
public struct SupervisionPersonaRef: Codable, Sendable, Equatable, Hashable {
    public let personaId: String
    public let personaKind: String
    public let personaVersion: String?
    public let displayName: String?

    public init(personaId: String, personaKind: String, personaVersion: String? = nil, displayName: String? = nil) {
        self.personaId = personaId
        self.personaKind = personaKind
        self.personaVersion = personaVersion
        self.displayName = displayName
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case personaId, personaKind, personaVersion, displayName
    }
}

/// Discriminated payload behind every `persona/update`. Each variant
/// carries one typed payload shape; clients dispatch on
/// `updateKind` and unwrap the typed associated value.
public enum SupervisionUpdatePayload: Sendable, Equatable {
    case control(SupervisionControlPayload)
    case feedback(SupervisionFeedbackPayload)
    case approval(SupervisionApprovalPayload)
    case handoff(SupervisionHandoffPayload)
    case checkpoint(SupervisionCheckpointPayload)
    case queuePosition(SupervisionQueuePositionPayload)
    case repairWorkerStatus(SupervisionRepairWorkerPayload)
    case receipt(SupervisionReceiptPayload)
}

public struct SupervisionControlPayload: Codable, Sendable, Equatable {
    public let action: SupervisionControlAction
    public let reason: String?

    public init(action: SupervisionControlAction, reason: String? = nil) {
        self.action = action
        self.reason = reason
    }
}

public struct SupervisionFeedbackPayload: Codable, Sendable, Equatable {
    public let kind: SupervisionFeedbackKind
    public let content: String
    public let sessionId: String?
    public let taskId: String?
    public let confidence: Double?
    public let expiry: String?

    public init(
        kind: SupervisionFeedbackKind,
        content: String,
        sessionId: String? = nil,
        taskId: String? = nil,
        confidence: Double? = nil,
        expiry: String? = nil
    ) {
        self.kind = kind
        self.content = content
        self.sessionId = sessionId
        self.taskId = taskId
        self.confidence = confidence
        self.expiry = expiry
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case kind, content, confidence, expiry, sessionId, taskId
    }
}

public struct SupervisionApprovalPayload: Codable, Sendable, Equatable {
    public let receiptId: String
    public let decision: SupervisionApprovalDecision
    public let decider: String?
    public let sideEffectClass: SupervisionApprovalSideEffectClass
    public let rationale: String?
    public let reason: String?

    public init(
        receiptId: String,
        decision: SupervisionApprovalDecision,
        decider: String? = nil,
        sideEffectClass: SupervisionApprovalSideEffectClass,
        rationale: String? = nil,
        reason: String? = nil
    ) {
        self.receiptId = receiptId
        self.decision = decision
        self.decider = decider
        self.sideEffectClass = sideEffectClass
        self.rationale = rationale
        self.reason = reason
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case decision, decider, rationale, reason, receiptId, sideEffectClass
    }
}

public struct SupervisionHandoffArtifact: Codable, Sendable, Equatable {
    public let fromPersona: String
    public let toPersona: String
    public let reason: String
    public let task: String
    public let evidence: [String]
    public let openQuestions: [String]
    public let allowedSideEffects: [String]
    public let deadline: String?

    public init(
        fromPersona: String,
        toPersona: String,
        reason: String,
        task: String,
        evidence: [String] = [],
        openQuestions: [String] = [],
        allowedSideEffects: [String] = [],
        deadline: String? = nil
    ) {
        self.fromPersona = fromPersona
        self.toPersona = toPersona
        self.reason = reason
        self.task = task
        self.evidence = evidence
        self.openQuestions = openQuestions
        self.allowedSideEffects = allowedSideEffects
        self.deadline = deadline
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case reason, task, evidence, deadline, fromPersona, toPersona, openQuestions, allowedSideEffects
    }
}

public struct SupervisionHandoffPayload: Codable, Sendable, Equatable {
    public let handoffId: String
    public let status: SupervisionHandoffStatus
    public let artifact: SupervisionHandoffArtifact

    public init(handoffId: String, status: SupervisionHandoffStatus, artifact: SupervisionHandoffArtifact) {
        self.handoffId = handoffId
        self.status = status
        self.artifact = artifact
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case status, artifact, handoffId }
}

public struct SupervisionCheckpointPayload: Codable, Sendable, Equatable {
    public let checkpointId: String
    public let name: String
    public let action: SupervisionCheckpointAction
    public let sessionId: String?
    public let taskId: String?
    public let resumeCoordinates: String?

    public init(
        checkpointId: String,
        name: String,
        action: SupervisionCheckpointAction,
        sessionId: String? = nil,
        taskId: String? = nil,
        resumeCoordinates: String? = nil
    ) {
        self.checkpointId = checkpointId
        self.name = name
        self.action = action
        self.sessionId = sessionId
        self.taskId = taskId
        self.resumeCoordinates = resumeCoordinates
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case name, action, checkpointId, sessionId, taskId, resumeCoordinates
    }
}

public struct SupervisionQueuePositionPayload: Codable, Sendable, Equatable {
    public let workKey: String
    public let queueDepth: Int
    public let position: Int
    public let queuedAt: String

    public init(workKey: String, queueDepth: Int, position: Int, queuedAt: String) {
        self.workKey = workKey
        self.queueDepth = queueDepth
        self.position = position
        self.queuedAt = queuedAt
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case position, workKey, queueDepth, queuedAt }
}

public struct SupervisionRepairWorkerPayload: Codable, Sendable, Equatable {
    public let repairWorkerId: String
    public let lifecycle: SupervisionRepairWorkerLifecycle
    public let leaseId: String?
    public let scratchpadUrl: String?
    public let lastHeartbeat: String?

    public init(
        repairWorkerId: String,
        lifecycle: SupervisionRepairWorkerLifecycle,
        leaseId: String? = nil,
        scratchpadUrl: String? = nil,
        lastHeartbeat: String? = nil
    ) {
        self.repairWorkerId = repairWorkerId
        self.lifecycle = lifecycle
        self.leaseId = leaseId
        self.scratchpadUrl = scratchpadUrl
        self.lastHeartbeat = lastHeartbeat
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case lifecycle, repairWorkerId, leaseId, scratchpadUrl, lastHeartbeat
    }
}

public struct SupervisionReceiptPayload: Codable, Sendable, Equatable {
    public let runId: String
    public let kind: String
    public let paidCostUSD: Double
    public let avoidedCostUSD: Double
    public let deterministicSteps: Int
    public let llmSteps: Int

    public init(
        runId: String,
        kind: String,
        paidCostUSD: Double,
        avoidedCostUSD: Double = 0,
        deterministicSteps: Int = 0,
        llmSteps: Int = 0
    ) {
        self.runId = runId
        self.kind = kind
        self.paidCostUSD = paidCostUSD
        self.avoidedCostUSD = avoidedCostUSD
        self.deterministicSteps = deterministicSteps
        self.llmSteps = llmSteps
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case kind, runId, paidCostUSD, avoidedCostUSD, deterministicSteps, llmSteps
    }
}

/// One frame on the multiplexed `persona/update` feed. Distinct from
/// `SupervisionEventEntry` (transcript representation) — this is the
/// wire event read off the bridge before any transcript projection.
public struct SupervisionEvent: Sendable, Equatable {
    public let eventId: Int64
    public let persona: SupervisionPersonaRef
    public let updateKind: SupervisionUpdateKind
    public let actor: String?
    public let occurredAt: String
    public let payload: SupervisionUpdatePayload

    public init(
        eventId: Int64,
        persona: SupervisionPersonaRef,
        updateKind: SupervisionUpdateKind,
        actor: String? = nil,
        occurredAt: String,
        payload: SupervisionUpdatePayload
    ) {
        self.eventId = eventId
        self.persona = persona
        self.updateKind = updateKind
        self.actor = actor
        self.occurredAt = occurredAt
        self.payload = payload
    }
}

extension SupervisionEvent: Codable {
    private enum CodingKeys: String, SnakeCaseCodingKey {
        case eventId, personaId, personaKind, personaVersion, displayName, updateKind, actor, occurredAt,
            payload
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        eventId = try container.decode(Int64.self, forKey: .eventId)
        persona = SupervisionPersonaRef(
            personaId: try container.decode(String.self, forKey: .personaId),
            personaKind: try container.decode(String.self, forKey: .personaKind),
            personaVersion: try container.decodeIfPresent(String.self, forKey: .personaVersion),
            displayName: try container.decodeIfPresent(String.self, forKey: .displayName)
        )
        updateKind = try container.decode(SupervisionUpdateKind.self, forKey: .updateKind)
        actor = try container.decodeIfPresent(String.self, forKey: .actor)
        occurredAt = try container.decode(String.self, forKey: .occurredAt)

        switch updateKind {
        case .control:
            payload = .control(try container.decode(SupervisionControlPayload.self, forKey: .payload))
        case .feedback:
            payload = .feedback(try container.decode(SupervisionFeedbackPayload.self, forKey: .payload))
        case .approval:
            payload = .approval(try container.decode(SupervisionApprovalPayload.self, forKey: .payload))
        case .handoff:
            payload = .handoff(try container.decode(SupervisionHandoffPayload.self, forKey: .payload))
        case .checkpoint:
            payload = .checkpoint(try container.decode(SupervisionCheckpointPayload.self, forKey: .payload))
        case .queuePosition:
            payload = .queuePosition(try container.decode(SupervisionQueuePositionPayload.self, forKey: .payload))
        case .repairWorkerStatus:
            payload = .repairWorkerStatus(try container.decode(SupervisionRepairWorkerPayload.self, forKey: .payload))
        case .receipt:
            payload = .receipt(try container.decode(SupervisionReceiptPayload.self, forKey: .payload))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(eventId, forKey: .eventId)
        try container.encode(persona.personaId, forKey: .personaId)
        try container.encode(persona.personaKind, forKey: .personaKind)
        try container.encodeIfPresent(persona.personaVersion, forKey: .personaVersion)
        try container.encodeIfPresent(persona.displayName, forKey: .displayName)
        try container.encode(updateKind, forKey: .updateKind)
        try container.encodeIfPresent(actor, forKey: .actor)
        try container.encode(occurredAt, forKey: .occurredAt)

        switch payload {
        case .control(let value): try container.encode(value, forKey: .payload)
        case .feedback(let value): try container.encode(value, forKey: .payload)
        case .approval(let value): try container.encode(value, forKey: .payload)
        case .handoff(let value): try container.encode(value, forKey: .payload)
        case .checkpoint(let value): try container.encode(value, forKey: .payload)
        case .queuePosition(let value): try container.encode(value, forKey: .payload)
        case .repairWorkerStatus(let value): try container.encode(value, forKey: .payload)
        case .receipt(let value): try container.encode(value, forKey: .payload)
        }
    }
}
