//
//  MergeCaptainTypes.swift
//  BurinApp
//
//  Typed mirrors of the `merge_captain.supervision_envelope` JSON the
//  `captain/supervise.harn` pipeline emits, plus the derived view-model
//  layer (`MergeCaptainSupervisionState`) the IDE Merge Captain pane
//  binds to. These types used to live in `Sources/BurinCore/MergeCaptain/`
//  alongside the Swift sweep host + supervision service that have since
//  been ported to a `.harn` pipeline (issue #821). They moved here when
//  the BurinCore module was deleted because the only Swift consumer left
//  is the IDE Merge Captain view tree.
//
//  Shape contract: this file mirrors the JSON the pipeline emits at
//  `Sources/BurinCore/Resources/pipelines/captain/supervise.harn`. Adding
//  a field in the pipeline requires bumping `version` (`MergeSweepSummary`)
//  or `schema_version` (`MergeCaptainSupervisionEnvelope`) and adding an
//  optional property here so old IDE binaries keep decoding new payloads.
//

import Foundation
import BurinCore

// MARK: - Sweep summary mirror

public struct MergeSweepSummary: Codable, Equatable, Sendable {
    public let type: String
    public let version: Int
    public let persona: String
    public let sweepId: String
    public let startedAtMs: Int64
    public let finishedAtMs: Int64
    public let prCount: Int
    public let byState: [String: Int]
    public let byAction: [String: Int]
    public let byRepo: [String: Int]
    public let receipts: [MergeReceipt]

    public init(
        type: String = "merge_sweep_summary",
        version: Int = 1,
        persona: String = "merge_captain",
        sweepId: String,
        startedAtMs: Int64,
        finishedAtMs: Int64,
        prCount: Int,
        byState: [String: Int],
        byAction: [String: Int],
        byRepo: [String: Int],
        receipts: [MergeReceipt]
    ) {
        self.type = type
        self.version = version
        self.persona = persona
        self.sweepId = sweepId
        self.startedAtMs = startedAtMs
        self.finishedAtMs = finishedAtMs
        self.prCount = prCount
        self.byState = byState
        self.byAction = byAction
        self.byRepo = byRepo
        self.receipts = receipts
    }

    private enum CodingKeys: String, CodingKey {
        case type = "_type"
        case version
        case persona
        case sweepId = "sweep_id"
        case startedAtMs = "started_at"
        case finishedAtMs = "finished_at"
        case prCount = "pr_count"
        case byState = "by_state"
        case byAction = "by_action"
        case byRepo = "by_repo"
        case receipts
    }
}

public struct MergeReceipt: Codable, Equatable, Sendable, Identifiable {
    public let type: String
    public let version: Int
    public let persona: String
    public let sweepId: String
    public let observedAtMs: Int64
    public let repo: String
    public let prNumber: Int
    public let prTitle: String
    public let headSha: String
    public let priorState: String
    public let classification: MergeClassification
    public let evidence: MergeEvidence
    public let approvalState: String
    public let commandsRun: [MergeCommand]
    public let checksObserved: [MergeCheck]
    public let finalOutcome: String
    public let repairRun: MergeRepairRunLink?
    public let policySummary: MergePolicySummary

    public var id: String { "\(repo)#\(prNumber)" }

    public init(
        type: String = "merge_receipt",
        version: Int = 1,
        persona: String = "merge_captain",
        sweepId: String,
        observedAtMs: Int64,
        repo: String,
        prNumber: Int,
        prTitle: String,
        headSha: String,
        priorState: String,
        classification: MergeClassification,
        evidence: MergeEvidence,
        approvalState: String,
        commandsRun: [MergeCommand],
        checksObserved: [MergeCheck],
        finalOutcome: String,
        repairRun: MergeRepairRunLink?,
        policySummary: MergePolicySummary
    ) {
        self.type = type
        self.version = version
        self.persona = persona
        self.sweepId = sweepId
        self.observedAtMs = observedAtMs
        self.repo = repo
        self.prNumber = prNumber
        self.prTitle = prTitle
        self.headSha = headSha
        self.priorState = priorState
        self.classification = classification
        self.evidence = evidence
        self.approvalState = approvalState
        self.commandsRun = commandsRun
        self.checksObserved = checksObserved
        self.finalOutcome = finalOutcome
        self.repairRun = repairRun
        self.policySummary = policySummary
    }

    private enum CodingKeys: String, CodingKey {
        case type = "_type"
        case version
        case persona
        case sweepId = "sweep_id"
        case observedAtMs = "observed_at"
        case repo
        case prNumber = "pr_number"
        case prTitle = "pr_title"
        case headSha = "head_sha"
        case priorState = "prior_state"
        case classification
        case evidence
        case approvalState = "approval_state"
        case commandsRun = "commands_run"
        case checksObserved = "checks_observed"
        case finalOutcome = "final_outcome"
        case repairRun = "repair_run"
        case policySummary = "policy_summary"
    }

    public var needsHumanApproval: Bool { approvalState == "needs_human" }

    public var inMergeQueue: Bool { evidence.snapshot.inMergeQueue }
}

public struct MergeClassification: Codable, Equatable, Sendable {
    public let state: String
    public let action: String
    public let reason: String

    public init(state: String, action: String, reason: String) {
        self.state = state
        self.action = action
        self.reason = reason
    }
}

public struct MergeEvidence: Codable, Equatable, Sendable {
    public let classifier: [String: MergeJSONValue]
    public let snapshot: MergeObservationSnapshot

    public init(classifier: [String: MergeJSONValue], snapshot: MergeObservationSnapshot) {
        self.classifier = classifier
        self.snapshot = snapshot
    }
}

public struct MergeObservationSnapshot: Codable, Equatable, Sendable {
    public let state: String
    public let draft: Bool
    public let mergeable: Bool?
    public let mergeableState: String
    public let behindBy: Int
    public let approvals: Int
    public let labels: [String]
    public let reviewDecision: String
    public let inMergeQueue: Bool
    public let mergeGroupActive: Bool
    public let failedRequiredChecks: [String]
    public let missingRequiredChecks: [String]

    public init(
        state: String,
        draft: Bool,
        mergeable: Bool?,
        mergeableState: String,
        behindBy: Int,
        approvals: Int,
        labels: [String],
        reviewDecision: String,
        inMergeQueue: Bool,
        mergeGroupActive: Bool,
        failedRequiredChecks: [String],
        missingRequiredChecks: [String]
    ) {
        self.state = state
        self.draft = draft
        self.mergeable = mergeable
        self.mergeableState = mergeableState
        self.behindBy = behindBy
        self.approvals = approvals
        self.labels = labels
        self.reviewDecision = reviewDecision
        self.inMergeQueue = inMergeQueue
        self.mergeGroupActive = mergeGroupActive
        self.failedRequiredChecks = failedRequiredChecks
        self.missingRequiredChecks = missingRequiredChecks
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case state, draft, mergeable, mergeableState, behindBy, approvals, labels, reviewDecision,
            inMergeQueue, mergeGroupActive, failedRequiredChecks, missingRequiredChecks
    }
}

public struct MergeCommand: Codable, Equatable, Sendable {
    public let action: String
    public let label: String?
    public let body: String?
    public let response: MergeJSONValue?
    public let bundleKind: String?
    public let status: String?
    public let approvalState: String?
    public let blockingActions: [String]?
    public let validationErrors: [String]?
    public let outputSummary: MergeRepairOutputSummary?
    public let results: [MergeLocalVerifyResult]?

    public init(
        action: String,
        label: String? = nil,
        body: String? = nil,
        response: MergeJSONValue? = nil,
        bundleKind: String? = nil,
        status: String? = nil,
        approvalState: String? = nil,
        blockingActions: [String]? = nil,
        validationErrors: [String]? = nil,
        outputSummary: MergeRepairOutputSummary? = nil,
        results: [MergeLocalVerifyResult]? = nil
    ) {
        self.action = action
        self.label = label
        self.body = body
        self.response = response
        self.bundleKind = bundleKind
        self.status = status
        self.approvalState = approvalState
        self.blockingActions = blockingActions
        self.validationErrors = validationErrors
        self.outputSummary = outputSummary
        self.results = results
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case action, label, body, response, bundleKind, status, approvalState, blockingActions,
            validationErrors, outputSummary, results
    }
}

public struct MergeLocalVerifyResult: Codable, Equatable, Sendable {
    public let name: String
    public let command: String
    public let exitCode: Int?
    public let status: String
    public let stdout: String
    public let stderr: String

    public init(
        name: String,
        command: String,
        exitCode: Int?,
        status: String,
        stdout: String,
        stderr: String
    ) {
        self.name = name
        self.command = command
        self.exitCode = exitCode
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case name, command, exitCode, status, stdout, stderr
    }
}

public struct MergeCheck: Codable, Equatable, Sendable {
    public let name: String
    public let status: String
    public let conclusion: String?

    public init(name: String, status: String, conclusion: String?) {
        self.name = name
        self.status = status
        self.conclusion = conclusion
    }
}

public struct MergePolicySummary: Codable, Equatable, Sendable {
    public let mergeMethod: String
    public let mergeQueueEnabled: Bool
    public let requiredReviewCount: Int
    public let blockingLabels: [String]
    public let requiredChecks: [String]

    public init(
        mergeMethod: String,
        mergeQueueEnabled: Bool,
        requiredReviewCount: Int,
        blockingLabels: [String],
        requiredChecks: [String]
    ) {
        self.mergeMethod = mergeMethod
        self.mergeQueueEnabled = mergeQueueEnabled
        self.requiredReviewCount = requiredReviewCount
        self.blockingLabels = blockingLabels
        self.requiredChecks = requiredChecks
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case mergeMethod, mergeQueueEnabled, requiredReviewCount, blockingLabels, requiredChecks
    }
}

public struct MergeRepairRunLink: Codable, Equatable, Sendable {
    public let type: String
    public let version: Int
    public let parentReceiptRef: MergeRepairParentRef?
    public let bundleKind: String?
    public let bundleRepo: String?
    public let bundlePrNumber: Int?
    public let approvalState: String?
    public let blockingActions: [String]
    public let status: String?
    public let validationErrors: [String]
    public let outputSummary: MergeRepairOutputSummary?
    public let startedAtMs: Int64?
    public let finishedAtMs: Int64?

    public init(
        type: String = "merge_captain.repair_run_link",
        version: Int = 1,
        parentReceiptRef: MergeRepairParentRef?,
        bundleKind: String?,
        bundleRepo: String?,
        bundlePrNumber: Int?,
        approvalState: String?,
        blockingActions: [String],
        status: String?,
        validationErrors: [String],
        outputSummary: MergeRepairOutputSummary?,
        startedAtMs: Int64?,
        finishedAtMs: Int64?
    ) {
        self.type = type
        self.version = version
        self.parentReceiptRef = parentReceiptRef
        self.bundleKind = bundleKind
        self.bundleRepo = bundleRepo
        self.bundlePrNumber = bundlePrNumber
        self.approvalState = approvalState
        self.blockingActions = blockingActions
        self.status = status
        self.validationErrors = validationErrors
        self.outputSummary = outputSummary
        self.startedAtMs = startedAtMs
        self.finishedAtMs = finishedAtMs
    }

    private enum CodingKeys: String, CodingKey {
        case type = "_type"
        case version
        case parentReceiptRef = "parent_receipt_ref"
        case bundleKind = "bundle_kind"
        case bundleRepo = "bundle_repo"
        case bundlePrNumber = "bundle_pr_number"
        case approvalState = "approval_state"
        case blockingActions = "blocking_actions"
        case status
        case validationErrors = "validation_errors"
        case outputSummary = "output_summary"
        case startedAtMs = "started_at"
        case finishedAtMs = "finished_at"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decodeIfPresent(String.self, forKey: .type) ?? "merge_captain.repair_run_link"
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        parentReceiptRef = try container.decodeIfPresent(MergeRepairParentRef.self, forKey: .parentReceiptRef)
        bundleKind = try container.decodeIfPresent(String.self, forKey: .bundleKind)
        bundleRepo = try container.decodeIfPresent(String.self, forKey: .bundleRepo)
        bundlePrNumber = try container.decodeIfPresent(Int.self, forKey: .bundlePrNumber)
        approvalState = try container.decodeIfPresent(String.self, forKey: .approvalState)
        blockingActions = try container.decodeIfPresent([String].self, forKey: .blockingActions) ?? []
        status = try container.decodeIfPresent(String.self, forKey: .status)
        validationErrors = try container.decodeIfPresent([String].self, forKey: .validationErrors) ?? []
        outputSummary = try container.decodeIfPresent(MergeRepairOutputSummary.self, forKey: .outputSummary)
        startedAtMs = try container.decodeIfPresent(Int64.self, forKey: .startedAtMs)
        finishedAtMs = try container.decodeIfPresent(Int64.self, forKey: .finishedAtMs)
    }
}

public struct MergeRepairParentRef: Codable, Equatable, Sendable {
    public let sweepId: String?
    public let repo: String?
    public let prNumber: Int?
    public let priorState: String?
    public let classificationReason: String?

    public init(
        sweepId: String?,
        repo: String?,
        prNumber: Int?,
        priorState: String?,
        classificationReason: String?
    ) {
        self.sweepId = sweepId
        self.repo = repo
        self.prNumber = prNumber
        self.priorState = priorState
        self.classificationReason = classificationReason
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case sweepId, repo, prNumber, priorState, classificationReason
    }
}

public struct MergeRepairOutputSummary: Codable, Equatable, Sendable {
    public let diagnosis: String?
    public let filesChangedCount: Int?
    public let testsRunCount: Int?
    public let commitsCreatedCount: Int?
    public let pushed: Bool?
    public let residualRisk: String?

    public init(
        diagnosis: String?,
        filesChangedCount: Int?,
        testsRunCount: Int?,
        commitsCreatedCount: Int?,
        pushed: Bool?,
        residualRisk: String?
    ) {
        self.diagnosis = diagnosis
        self.filesChangedCount = filesChangedCount
        self.testsRunCount = testsRunCount
        self.commitsCreatedCount = commitsCreatedCount
        self.pushed = pushed
        self.residualRisk = residualRisk
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case diagnosis, filesChangedCount, testsRunCount, commitsCreatedCount, pushed, residualRisk
    }
}

/// Untyped JSON value for fields whose schema Harn evolves freely
/// (`evidence.classifier`, command response payloads). Stored as raw
/// JSON so the surface can render whatever Harn produced without us
/// having to chase per-action types.
public enum MergeJSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([MergeJSONValue])
    case object([String: MergeJSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([MergeJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: MergeJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    public var displayString: String {
        switch self {
        case .null: return "—"
        case .bool(let value): return value ? "true" : "false"
        case .int(let value): return String(value)
        case .double(let value): return String(value)
        case .string(let value): return value
        case .array(let value): return "[" + value.map(\.displayString).joined(separator: ", ") + "]"
        case .object(let value):
            return "{" + value
                .sorted { $0.key < $1.key }
                .map { "\($0.key): \($0.value.displayString)" }
                .joined(separator: ", ") + "}"
        }
    }
}
