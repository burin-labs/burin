//
//  Types.swift
//  BurinCore
//
//  Codable schema for the PR-monitor workflow envelope produced by
//  `pipelines/pr/monitor.harn`. The orchestration that used to live
//  in Swift `Sources/BurinCore/WorkflowDriven/` moved to that pipeline
//  in #822 (P6); these types remain as the wire format that the
//  `pr-monitor` pipeline emits and the `OncallCaptainSupervision`
//  projection, IDE GitHub PR view, and host machine envelope all
//  consume. Nothing here invokes git or `gh` — that lives in Harn
//  now and shells through `process.exec`.
//

import Foundation

public struct PRMonitorWorkflowBundle: Codable, Equatable, Sendable {
    public let id: String
    public let repository: String
    public let pullRequestNumber: Int
    public let pullRequestURL: String?
    public let title: String
    public let headRef: String
    public let baseRef: String
    public let headSHA: String?
    public let projectRoot: String
    public let worktreePath: String?
    public let setupCommands: [String]
    public let verificationCommands: [String]
    public let repairCommands: [String]
    public let updatePullRequest: Bool
    public let logQueryFollowup: PRMonitorLogQueryFollowup?
    public let createdAt: String

    public init(
        id: String,
        repository: String,
        pullRequestNumber: Int,
        pullRequestURL: String? = nil,
        title: String,
        headRef: String,
        baseRef: String,
        headSHA: String? = nil,
        projectRoot: String,
        worktreePath: String? = nil,
        setupCommands: [String] = [],
        verificationCommands: [String],
        repairCommands: [String] = [],
        updatePullRequest: Bool = true,
        logQueryFollowup: PRMonitorLogQueryFollowup? = nil,
        createdAt: String
    ) {
        self.id = id
        self.repository = repository
        self.pullRequestNumber = pullRequestNumber
        self.pullRequestURL = pullRequestURL
        self.title = title
        self.headRef = headRef
        self.baseRef = baseRef
        self.headSHA = headSHA
        self.projectRoot = projectRoot
        self.worktreePath = worktreePath
        self.setupCommands = setupCommands
        self.verificationCommands = verificationCommands
        self.repairCommands = repairCommands
        self.updatePullRequest = updatePullRequest
        self.logQueryFollowup = logQueryFollowup
        self.createdAt = createdAt
    }
}

public struct PRMonitorLogQueryFollowup: Codable, Equatable, Sendable {
    public let connectorId: String
    public let query: String
    public let delaySeconds: Int
    public let service: String?
    public let prompt: String

    public init(
        connectorId: String,
        query: String,
        delaySeconds: Int = 600,
        service: String? = nil,
        prompt: String
    ) {
        self.connectorId = connectorId
        self.query = query
        self.delaySeconds = delaySeconds
        self.service = service
        self.prompt = prompt
    }
}

public struct PRMonitorSnapshot: Codable, Equatable, Sendable {
    public let pullRequestNumber: Int
    public let title: String
    public let url: String?
    public let headRef: String
    public let baseRef: String
    public let headSHA: String?
    public let isMerged: Bool
    public let mergeable: Bool?
    public let checks: [PRMonitorCheck]
    public let reviews: [PRMonitorReview]
    public let updatedAt: String?

    public init(
        pullRequestNumber: Int,
        title: String,
        url: String? = nil,
        headRef: String,
        baseRef: String,
        headSHA: String? = nil,
        isMerged: Bool = false,
        mergeable: Bool? = true,
        checks: [PRMonitorCheck] = [],
        reviews: [PRMonitorReview] = [],
        updatedAt: String? = nil
    ) {
        self.pullRequestNumber = pullRequestNumber
        self.title = title
        self.url = url
        self.headRef = headRef
        self.baseRef = baseRef
        self.headSHA = headSHA
        self.isMerged = isMerged
        self.mergeable = mergeable
        self.checks = checks
        self.reviews = reviews
        self.updatedAt = updatedAt
    }

    public var failingChecks: [PRMonitorCheck] {
        checks.filter(\.isFailing)
    }

    public var requiresHumanJudgment: Bool {
        reviews.contains { review in
            review.state.uppercased() == "CHANGES_REQUESTED"
        }
    }

    public var triggerKind: PRMonitorTriggerKind {
        if isMerged { return .mergeCompletion }
        if mergeable == false { return .mergeConflict }
        if !failingChecks.isEmpty { return .checkFailure }
        if requiresHumanJudgment { return .reviewUpdate }
        return .poll
    }
}

public struct PRMonitorCheck: Codable, Equatable, Sendable {
    public let name: String
    public let status: String
    public let conclusion: String?
    public let detailsURL: String?

    public init(name: String, status: String, conclusion: String? = nil, detailsURL: String? = nil) {
        self.name = name
        self.status = status
        self.conclusion = conclusion
        self.detailsURL = detailsURL
    }

    public var isFailing: Bool {
        guard let conclusion = conclusion?.lowercased() else { return false }
        return [
            "failure",
            "timed_out",
            "cancelled",
            "action_required",
            "startup_failure"
        ].contains(conclusion)
    }
}

public struct PRMonitorReview: Codable, Equatable, Sendable {
    public let author: String
    public let state: String
    public let submittedAt: String?

    public init(author: String, state: String, submittedAt: String? = nil) {
        self.author = author
        self.state = state
        self.submittedAt = submittedAt
    }
}

public enum PRMonitorTriggerKind: String, Codable, Equatable, Sendable {
    case poll
    case checkFailure
    case reviewUpdate
    case mergeConflict
    case mergeCompletion
    case delayedLogCheck = "delayed_log_check"
}

public enum PRMonitorWorkflowStatus: String, Codable, Equatable, Sendable {
    case monitoring
    case noAction
    case repaired
    case blocked
    case merged
}

public enum PRMonitorReceiptStatus: String, Codable, Equatable, Sendable {
    case info
    case success
    case warning
    case blocked
}

public struct PRMonitorWorkflowReceipt: Codable, Equatable, Sendable {
    public let id: String
    public let kind: String
    public let status: PRMonitorReceiptStatus
    public let summary: String
    public let detail: String?
    public let timestamp: String

    public init(
        id: String,
        kind: String,
        status: PRMonitorReceiptStatus,
        summary: String,
        detail: String? = nil,
        timestamp: String
    ) {
        self.id = id
        self.kind = kind
        self.status = status
        self.summary = summary
        self.detail = detail
        self.timestamp = timestamp
    }
}

public struct PRMonitorApprovalRequest: Codable, Equatable, Sendable {
    public let id: String
    public let reason: String
    public let summary: String
    public let suggestedAction: String
    public let timestamp: String

    public init(id: String, reason: String, summary: String, suggestedAction: String, timestamp: String) {
        self.id = id
        self.reason = reason
        self.summary = summary
        self.suggestedAction = suggestedAction
        self.timestamp = timestamp
    }
}

public struct PRMonitorTranscriptAwakening: Codable, Equatable, Sendable {
    public let id: String
    public let trigger: PRMonitorTriggerKind
    public let message: String
    public let continuationPrompt: String?
    public let scheduledAt: String?
    public let timestamp: String

    public init(
        id: String,
        trigger: PRMonitorTriggerKind,
        message: String,
        continuationPrompt: String? = nil,
        scheduledAt: String? = nil,
        timestamp: String
    ) {
        self.id = id
        self.trigger = trigger
        self.message = message
        self.continuationPrompt = continuationPrompt
        self.scheduledAt = scheduledAt
        self.timestamp = timestamp
    }
}

public struct PRMonitorWorkflowEvent: Codable, Equatable, Sendable {
    public let kind: String
    public let summary: String
    public let timestamp: String

    public init(kind: String, summary: String, timestamp: String) {
        self.kind = kind
        self.summary = summary
        self.timestamp = timestamp
    }
}

public struct PRMonitorCommandResult: Codable, Equatable, Sendable {
    public let command: String
    public let exitCode: Int32
    public let output: String

    public init(command: String, exitCode: Int32, output: String = "") {
        self.command = command
        self.exitCode = exitCode
        self.output = output
    }

    public var succeeded: Bool { exitCode == 0 }
}

public struct PRMonitorWorkspaceHandle: Codable, Equatable, Sendable {
    public let path: String
    public let reused: Bool

    public init(path: String, reused: Bool) {
        self.path = path
        self.reused = reused
    }
}

public struct PRMonitorWorkflowReport: Codable, Equatable, Sendable {
    public let bundle: PRMonitorWorkflowBundle
    public let snapshot: PRMonitorSnapshot
    public let status: PRMonitorWorkflowStatus
    public let trigger: PRMonitorTriggerKind
    public let worktree: PRMonitorWorkspaceHandle?
    public let events: [PRMonitorWorkflowEvent]
    public let receipts: [PRMonitorWorkflowReceipt]
    public let approvalRequests: [PRMonitorApprovalRequest]
    public let transcriptAwakenings: [PRMonitorTranscriptAwakening]
    public let commandResults: [PRMonitorCommandResult]
    public let logQueryResult: PRMonitorLogQueryResult?

    public init(
        bundle: PRMonitorWorkflowBundle,
        snapshot: PRMonitorSnapshot,
        status: PRMonitorWorkflowStatus,
        trigger: PRMonitorTriggerKind,
        worktree: PRMonitorWorkspaceHandle?,
        events: [PRMonitorWorkflowEvent],
        receipts: [PRMonitorWorkflowReceipt],
        approvalRequests: [PRMonitorApprovalRequest],
        transcriptAwakenings: [PRMonitorTranscriptAwakening],
        commandResults: [PRMonitorCommandResult],
        logQueryResult: PRMonitorLogQueryResult? = nil
    ) {
        self.bundle = bundle
        self.snapshot = snapshot
        self.status = status
        self.trigger = trigger
        self.worktree = worktree
        self.events = events
        self.receipts = receipts
        self.approvalRequests = approvalRequests
        self.transcriptAwakenings = transcriptAwakenings
        self.commandResults = commandResults
        self.logQueryResult = logQueryResult
    }
}

public enum PRMonitorLogQueryStatus: String, Codable, Equatable, Sendable {
    case healthy
    case anomaliesDetected = "anomalies_detected"
    case connectorUnavailable = "connector_unavailable"
}

public struct PRMonitorLogQueryResult: Codable, Equatable, Sendable {
    public let connectorId: String
    public let status: PRMonitorLogQueryStatus
    public let summary: String
    public let matchingLines: Int
    public let detail: String?
    public let recoveryHint: String?
    public let queriedAt: String

    public init(
        connectorId: String,
        status: PRMonitorLogQueryStatus,
        summary: String,
        matchingLines: Int = 0,
        detail: String? = nil,
        recoveryHint: String? = nil,
        queriedAt: String
    ) {
        self.connectorId = connectorId
        self.status = status
        self.summary = summary
        self.matchingLines = matchingLines
        self.detail = detail
        self.recoveryHint = recoveryHint
        self.queriedAt = queriedAt
    }
}

public enum PRMonitorWorkflowDates {
    public static func string(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
