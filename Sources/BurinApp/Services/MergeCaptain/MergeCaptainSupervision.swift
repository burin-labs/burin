//
//  MergeCaptainSupervision.swift
//  BurinApp
//
//  View-model + envelope mirrors layered on top of the sweep model types
//  in MergeCaptainTypes.swift. Split out so the file stays under the
//  swiftlint 1000-LOC ceiling. Issue #821.
//

import Foundation
import BurinCore

// MARK: - Supervision view-model

public struct MergeCaptainSupervisionState: Equatable, Sendable {
    public let sweep: MergeSweepSummary
    public let lifecycle: MergeCaptainLifecycle
    public let generatedAt: Date

    public init(
        sweep: MergeSweepSummary,
        lifecycle: MergeCaptainLifecycle,
        generatedAt: Date
    ) {
        self.sweep = sweep
        self.lifecycle = lifecycle
        self.generatedAt = generatedAt
    }

    /// Repos in the sweep: harn first, then every other repo alphabetically.
    /// Mirrors `ordered_repos` in `lib/captain/envelope.harn`.
    public var repos: [String] {
        let ordered = ["burin-labs/harn"]
        let present = Set(sweep.receipts.map(\.repo))
        let primary = ordered.filter(present.contains)
        let extras = present.subtracting(primary).sorted()
        return primary + extras
    }

    public func receipts(for repo: String) -> [MergeReceipt] {
        sweep.receipts
            .filter { $0.repo == repo }
            .sorted { lhs, rhs in
                if lhs.classification.action != rhs.classification.action {
                    return mergeActionRank(lhs.classification.action) < mergeActionRank(rhs.classification.action)
                }
                return lhs.prNumber < rhs.prNumber
            }
    }

    public var pendingApprovals: [MergeApprovalRequest] {
        sweep.receipts
            .filter(\.needsHumanApproval)
            .map { receipt in
                MergeApprovalRequest(
                    receipt: receipt,
                    kind: MergeApprovalKind.classify(receipt: receipt)
                )
            }
            .sorted { lhs, rhs in
                if lhs.kind.rank != rhs.kind.rank { return lhs.kind.rank < rhs.kind.rank }
                if lhs.receipt.repo != rhs.receipt.repo { return lhs.receipt.repo < rhs.receipt.repo }
                return lhs.receipt.prNumber < rhs.receipt.prNumber
            }
    }

    public var repairWorkers: [MergeReceipt] {
        sweep.receipts.filter { $0.repairRun != nil }
    }

    public var finalReceipts: [MergeReceipt] {
        sweep.receipts
            .filter { receipt in
                let outcome = receipt.finalOutcome
                return outcome == "merged" || outcome == "closed" || outcome == "escalated"
            }
            .sorted { $0.observedAtMs > $1.observedAtMs }
    }
}

public struct MergeCaptainLifecycle: Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        case inactive
        case starting
        case idle
        case running
        case paused
        case draining
        case failed
        case disabled
        case unknown

        public var displayName: String {
            switch self {
            case .inactive: return String(localized: "Inactive")
            case .starting: return String(localized: "Starting")
            case .idle: return String(localized: "Idle")
            case .running: return String(localized: "Running")
            case .paused: return String(localized: "Paused")
            case .draining: return String(localized: "Draining")
            case .failed: return String(localized: "Failed")
            case .disabled: return String(localized: "Disabled")
            case .unknown: return String(localized: "Unknown")
            }
        }
    }

    public let state: State
    public let lastRun: String?
    public let nextScheduledRun: String?
    public let queuedEvents: Int
    public let disabledEvents: Int
    public let activeLeaseId: String?
    public let lastError: String?
    public let budget: MergeCaptainBudget?

    public init(
        state: State,
        lastRun: String?,
        nextScheduledRun: String?,
        queuedEvents: Int,
        disabledEvents: Int,
        activeLeaseId: String?,
        lastError: String?,
        budget: MergeCaptainBudget?
    ) {
        self.state = state
        self.lastRun = lastRun
        self.nextScheduledRun = nextScheduledRun
        self.queuedEvents = queuedEvents
        self.disabledEvents = disabledEvents
        self.activeLeaseId = activeLeaseId
        self.lastError = lastError
        self.budget = budget
    }

    public init(envelope: MergeCaptainLifecycleEnvelope) {
        self.state = envelope.state
        self.lastRun = envelope.lastRun
        self.nextScheduledRun = envelope.nextScheduledRun
        self.queuedEvents = envelope.queuedEvents
        self.disabledEvents = envelope.disabledEvents
        self.activeLeaseId = envelope.activeLeaseId
        self.lastError = envelope.lastError
        self.budget = MergeCaptainBudget(
            dailyUsd: nil,
            spentTodayUsd: 0,
            remainingTodayUsd: envelope.remainingTodayUsd,
            maxTokens: nil,
            tokensToday: 0,
            exhausted: envelope.exhausted
        )
    }
}

public struct MergeCaptainBudget: Equatable, Sendable {
    public let dailyUsd: Double?
    public let spentTodayUsd: Double
    public let remainingTodayUsd: Double?
    public let maxTokens: Int?
    public let tokensToday: Int
    public let exhausted: Bool

    public init(
        dailyUsd: Double?,
        spentTodayUsd: Double,
        remainingTodayUsd: Double?,
        maxTokens: Int?,
        tokensToday: Int,
        exhausted: Bool
    ) {
        self.dailyUsd = dailyUsd
        self.spentTodayUsd = spentTodayUsd
        self.remainingTodayUsd = remainingTodayUsd
        self.maxTokens = maxTokens
        self.tokensToday = tokensToday
        self.exhausted = exhausted
    }

}

public struct MergeApprovalRequest: Equatable, Sendable, Identifiable {
    public let receipt: MergeReceipt
    public let kind: MergeApprovalKind

    public init(receipt: MergeReceipt, kind: MergeApprovalKind) {
        self.receipt = receipt
        self.kind = kind
    }

    public var id: String { "\(kind.rawValue)/\(receipt.id)" }
}

/// Approval categories the merge captain produces. The names line up
/// with the per-repo `repair_worker.require_human_for` policy entries
/// (force_push, admin_merge, semantic_repair, release_tag, branch_delete)
/// plus the umbrella categories for blocked/conflict/local-repair PRs.
public enum MergeApprovalKind: String, CaseIterable, Sendable {
    case forcePush = "force_push"
    case adminMerge = "admin_merge"
    case semanticRepair = "semantic_repair"
    case releaseTag = "release_tag"
    case branchDelete = "branch_delete"
    case mergeConflict = "merge_conflict"
    case missingApproval = "missing_approval"
    case ciFailure = "ci_failure"
    case blockedLabel = "blocked_label"
    case other

    public var rank: Int {
        switch self {
        case .forcePush: return 0
        case .adminMerge: return 1
        case .branchDelete: return 2
        case .releaseTag: return 3
        case .semanticRepair: return 4
        case .ciFailure: return 5
        case .mergeConflict: return 6
        case .missingApproval: return 7
        case .blockedLabel: return 8
        case .other: return 9
        }
    }

    public var displayName: String {
        switch self {
        case .forcePush: return String(localized: "Force push")
        case .adminMerge: return String(localized: "Admin merge")
        case .semanticRepair: return String(localized: "Semantic repair")
        case .releaseTag: return String(localized: "Release tag")
        case .branchDelete: return String(localized: "Branch delete")
        case .mergeConflict: return String(localized: "Merge conflict")
        case .missingApproval: return String(localized: "Missing approval")
        case .ciFailure: return String(localized: "CI failure")
        case .blockedLabel: return String(localized: "Blocked label")
        case .other: return String(localized: "Approval")
        }
    }

    public static func classify(receipt: MergeReceipt) -> MergeApprovalKind {
        if let repair = receipt.repairRun, !repair.blockingActions.isEmpty {
            switch repair.blockingActions[0] {
            case "force_push": return .forcePush
            case "admin_merge": return .adminMerge
            case "semantic_repair": return .semanticRepair
            case "release_tag": return .releaseTag
            case "branch_delete": return .branchDelete
            default: break
            }
        }
        let action = receipt.classification.action
        let state = receipt.classification.state
        if state == "dirty" || action == "comment" && receipt.evidence.snapshot.mergeableState == "dirty" {
            return .mergeConflict
        }
        if action == "request_review" {
            return .missingApproval
        }
        if state == "local_repair" || action == "run_local_verification" {
            return .ciFailure
        }
        if state == "blocked" {
            return .blockedLabel
        }
        return .other
    }
}

private func mergeActionRank(_ action: String) -> Int {
    switch action {
    case "enqueue_merge_queue": return 0
    case "run_local_verification": return 1
    case "request_review": return 2
    case "comment": return 3
    case "update_branch": return 4
    case "add_label": return 5
    case "escalate_human": return 6
    case "wait": return 7
    case "noop": return 8
    case "mark_merged": return 9
    case "archive": return 10
    default: return 11
    }
}

// MARK: - Supervision envelope (stable JSON contract)

public struct MergeCaptainSupervisionEnvelope: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let persona: String
    public let lifecycle: MergeCaptainLifecycleEnvelope
    public let sweep: MergeSweepSummary
    public let pendingApprovals: [MergeApprovalEnvelope]
    public let repairWorkers: [MergeRepairWorkerEnvelope]
    public let receipts: [MergeReceiptEnvelope]

    public init(state: MergeCaptainSupervisionState) {
        self.schemaVersion = Self.currentSchemaVersion
        self.persona = state.sweep.persona
        self.lifecycle = MergeCaptainLifecycleEnvelope(lifecycle: state.lifecycle)
        self.sweep = state.sweep
        self.pendingApprovals = state.pendingApprovals.map(MergeApprovalEnvelope.init(from:))
        self.repairWorkers = state.repairWorkers.map(MergeRepairWorkerEnvelope.init(from:))
        self.receipts = state.finalReceipts.map(MergeReceiptEnvelope.init(from:))
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        guard schemaVersion == Self.currentSchemaVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion,
                in: container,
                debugDescription: "Unsupported merge-captain supervision schema version \(schemaVersion)"
            )
        }
        persona = try container.decode(String.self, forKey: .persona)
        guard persona == "merge_captain" else {
            throw DecodingError.dataCorruptedError(
                forKey: .persona,
                in: container,
                debugDescription: "Unexpected merge-captain persona \(persona)"
            )
        }
        lifecycle = try container.decode(MergeCaptainLifecycleEnvelope.self, forKey: .lifecycle)
        sweep = try container.decode(MergeSweepSummary.self, forKey: .sweep)
        let expectedPersona = persona
        let expectedSweepId = sweep.sweepId
        let expectedByState = Dictionary(grouping: sweep.receipts, by: { $0.classification.state })
            .mapValues(\.count)
        let expectedByAction = Dictionary(grouping: sweep.receipts, by: { $0.classification.action })
            .mapValues(\.count)
        let expectedByRepo = Dictionary(grouping: sweep.receipts, by: \.repo).mapValues(\.count)
        guard sweep.type == "merge_sweep_summary",
              sweep.version == 1,
              sweep.persona == expectedPersona,
              !expectedSweepId.isEmpty,
              sweep.prCount == sweep.receipts.count,
              sweep.byState == expectedByState,
              sweep.byAction == expectedByAction,
              sweep.byRepo == expectedByRepo,
              sweep.receipts.allSatisfy({ receipt in
                  receipt.type == "merge_receipt"
                      && receipt.version == 1
                      && receipt.persona == expectedPersona
                      && receipt.sweepId == expectedSweepId
              })
        else {
            throw DecodingError.dataCorruptedError(
                forKey: .sweep,
                in: container,
                debugDescription: "Invalid merge-captain sweep contract"
            )
        }
        let decodedPendingApprovals = try container.decode(
            [MergeApprovalEnvelope].self,
            forKey: .pendingApprovals
        )
        let decodedRepairWorkers = try container.decode(
            [MergeRepairWorkerEnvelope].self,
            forKey: .repairWorkers
        )
        let decodedReceipts = try container.decode([MergeReceiptEnvelope].self, forKey: .receipts)
        let projected = MergeCaptainSupervisionState(
            sweep: sweep,
            lifecycle: MergeCaptainLifecycle(envelope: lifecycle),
            generatedAt: .distantPast
        )
        guard decodedPendingApprovals == projected.pendingApprovals.map(MergeApprovalEnvelope.init(from:)),
              decodedRepairWorkers == projected.repairWorkers.map(MergeRepairWorkerEnvelope.init(from:)),
              decodedReceipts == projected.finalReceipts.map(MergeReceiptEnvelope.init(from:))
        else {
            throw DecodingError.dataCorruptedError(
                forKey: .sweep,
                in: container,
                debugDescription: "Merge-captain projections do not match the authoritative sweep"
            )
        }
        pendingApprovals = decodedPendingApprovals
        repairWorkers = decodedRepairWorkers
        receipts = decodedReceipts
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case schemaVersion, persona, lifecycle, sweep, pendingApprovals, repairWorkers, receipts
    }
}

public struct MergeCaptainLifecycleEnvelope: Codable, Equatable, Sendable {
    public let state: MergeCaptainLifecycle.State
    public let lastRun: String?
    public let nextScheduledRun: String?
    public let queuedEvents: Int
    public let disabledEvents: Int
    public let activeLeaseId: String?
    public let lastError: String?
    public let remainingTodayUsd: Double?
    public let exhausted: Bool

    public init(lifecycle: MergeCaptainLifecycle) {
        self.state = lifecycle.state
        self.lastRun = lifecycle.lastRun
        self.nextScheduledRun = lifecycle.nextScheduledRun
        self.queuedEvents = lifecycle.queuedEvents
        self.disabledEvents = lifecycle.disabledEvents
        self.activeLeaseId = lifecycle.activeLeaseId
        self.lastError = lifecycle.lastError
        self.remainingTodayUsd = lifecycle.budget?.remainingTodayUsd
        self.exhausted = lifecycle.budget?.exhausted ?? false
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case state, lastRun, nextScheduledRun, queuedEvents, disabledEvents, activeLeaseId, lastError,
            remainingTodayUsd, exhausted
    }
}

public enum MergeCaptainLifecycleAction: String, Codable, Equatable, Sendable {
    case pause
    case resume
    case stop
}

public struct MergeCaptainLifecycleActionEnvelope: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let persona: String
    public let action: MergeCaptainLifecycleAction
    public let lifecycle: MergeCaptainLifecycleEnvelope

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        guard schemaVersion == MergeCaptainSupervisionEnvelope.currentSchemaVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion,
                in: container,
                debugDescription: "Unsupported merge-captain lifecycle schema version \(schemaVersion)"
            )
        }
        persona = try container.decode(String.self, forKey: .persona)
        guard persona == "merge_captain" else {
            throw DecodingError.dataCorruptedError(
                forKey: .persona,
                in: container,
                debugDescription: "Unexpected merge-captain persona \(persona)"
            )
        }
        action = try container.decode(MergeCaptainLifecycleAction.self, forKey: .action)
        lifecycle = try container.decode(MergeCaptainLifecycleEnvelope.self, forKey: .lifecycle)
        let requiredState: MergeCaptainLifecycle.State? = switch action {
        case .pause: .paused
        case .stop: .disabled
        case .resume: nil
        }
        guard requiredState == nil || lifecycle.state == requiredState else {
            throw DecodingError.dataCorruptedError(
                forKey: .lifecycle,
                in: container,
                debugDescription: "Lifecycle state does not match merge-captain action"
            )
        }
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case schemaVersion, persona, action, lifecycle }
}

public struct MergeApprovalEnvelope: Codable, Equatable, Sendable {
    public let kind: String
    public let kindLabel: String
    public let repo: String
    public let prNumber: Int
    public let prTitle: String
    public let approvalState: String
    public let classificationState: String
    public let classificationAction: String
    public let classificationReason: String

    public init(from request: MergeApprovalRequest) {
        self.kind = request.kind.rawValue
        self.kindLabel = request.kind.displayName
        self.repo = request.receipt.repo
        self.prNumber = request.receipt.prNumber
        self.prTitle = request.receipt.prTitle
        self.approvalState = request.receipt.approvalState
        self.classificationState = request.receipt.classification.state
        self.classificationAction = request.receipt.classification.action
        self.classificationReason = request.receipt.classification.reason
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case kind, kindLabel, repo, prNumber, prTitle, approvalState, classificationState,
            classificationAction, classificationReason
    }
}

public struct MergeRepairWorkerEnvelope: Codable, Equatable, Sendable {
    public let repo: String
    public let prNumber: Int
    public let prTitle: String
    public let bundleKind: String?
    public let status: String?
    public let approvalState: String?
    public let blockingActions: [String]
    public let validationErrors: [String]
    public let outputSummary: MergeRepairOutputSummary?

    public init(from receipt: MergeReceipt) {
        self.repo = receipt.repo
        self.prNumber = receipt.prNumber
        self.prTitle = receipt.prTitle
        self.bundleKind = receipt.repairRun?.bundleKind
        self.status = receipt.repairRun?.status
        self.approvalState = receipt.repairRun?.approvalState
        self.blockingActions = receipt.repairRun?.blockingActions ?? []
        self.validationErrors = receipt.repairRun?.validationErrors ?? []
        self.outputSummary = receipt.repairRun?.outputSummary
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case repo, prNumber, prTitle, bundleKind, status, approvalState, blockingActions, validationErrors,
            outputSummary
    }
}

public struct MergeReceiptEnvelope: Codable, Equatable, Sendable {
    public let repo: String
    public let prNumber: Int
    public let prTitle: String
    public let finalOutcome: String
    public let classificationState: String
    public let classificationAction: String
    public let observedAtMs: Int64

    public init(from receipt: MergeReceipt) {
        self.repo = receipt.repo
        self.prNumber = receipt.prNumber
        self.prTitle = receipt.prTitle
        self.finalOutcome = receipt.finalOutcome
        self.classificationState = receipt.classification.state
        self.classificationAction = receipt.classification.action
        self.observedAtMs = receipt.observedAtMs
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case repo, prNumber, prTitle, finalOutcome, classificationState, classificationAction, observedAtMs
    }
}
