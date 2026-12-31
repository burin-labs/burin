//
//  HarnOrchestratorSidebarModels.swift
//  burin
//

import BurinCore
import Foundation

struct HarnSidebarCommandResult: Equatable, Sendable {
    let output: String
    let exitCode: Int32
}
enum HarnOrchestratorRuntimeState: Equatable {
    case unresolved
    case starting
    case running(bind: String)
    case notRunning(bind: String?)
    case unavailable(message: String)
}

struct HarnTriggerSummary: Identifiable, Equatable {
    let id: String
    let provider: String
    let kind: String
    let state: String
    let version: Int
    let handlerKind: String
    let received: Int
    let dispatched: Int
    let failed: Int
    let dlq: Int
    let inFlight: Int
    let lastReceivedMs: Int64?
    let flowControl: HarnTriggerFlowControl?
    let rawJSON: String

    var lastReceivedText: String {
        guard let lastReceivedMs else { return "Never" }
        let date = Date(timeIntervalSince1970: TimeInterval(lastReceivedMs) / 1000)
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

struct HarnTriggerFlowControl: Equatable {
    let mode: String?
    let throttleExpression: String?
    let rateLimitExpression: String?
    let debounceExpression: String?
    let singletonExpression: String?
    let batchExpression: String?
    let priorityExpression: String?
    let maxConcurrent: Int?
    let queueDepthByKey: [HarnTriggerQueueDepth]?
    let rateLimitUtilization: HarnTriggerRateLimitUtilization?
    let costBudget: HarnTriggerCostBudget?
    let usesApproximation: Bool

    var hasAnyConfiguredState: Bool {
        mode != nil
            || throttleExpression != nil
            || rateLimitExpression != nil
            || debounceExpression != nil
            || singletonExpression != nil
            || batchExpression != nil
            || priorityExpression != nil
            || maxConcurrent != nil
            || queueDepthByKey != nil
            || rateLimitUtilization != nil
            || costBudget != nil
    }

    var sortedQueueDepthByKey: [HarnTriggerQueueDepth]? {
        queueDepthByKey?.sorted {
            if $0.depth == $1.depth {
                return $0.key.localizedStandardCompare($1.key) == .orderedAscending
            }
            return $0.depth > $1.depth
        }
    }

    fileprivate func mergingApproximation(_ approximation: HarnTriggerFlowControlApproximation?) -> HarnTriggerFlowControl {
        guard let approximation else { return self }

        let mergedQueueDepth = queueDepthByKey ?? approximation.queueDepthByKey
        let mergedRateLimit = rateLimitUtilization ?? approximation.rateLimitUtilization
        let mergedCostBudget = costBudget ?? approximation.costBudget
        let didApproximate = usesApproximation
            || approximation.queueDepthByKey != nil
            || approximation.rateLimitUtilization != nil
            || approximation.costBudget != nil

        return HarnTriggerFlowControl(
            mode: mode,
            throttleExpression: throttleExpression,
            rateLimitExpression: rateLimitExpression,
            debounceExpression: debounceExpression,
            singletonExpression: singletonExpression,
            batchExpression: batchExpression,
            priorityExpression: priorityExpression,
            maxConcurrent: maxConcurrent,
            queueDepthByKey: mergedQueueDepth,
            rateLimitUtilization: mergedRateLimit,
            costBudget: mergedCostBudget,
            usesApproximation: didApproximate
        )
    }

    fileprivate static func approximationOnly(_ approximation: HarnTriggerFlowControlApproximation) -> HarnTriggerFlowControl {
        HarnTriggerFlowControl(
            mode: nil,
            throttleExpression: nil,
            rateLimitExpression: nil,
            debounceExpression: nil,
            singletonExpression: nil,
            batchExpression: nil,
            priorityExpression: nil,
            maxConcurrent: nil,
            queueDepthByKey: approximation.queueDepthByKey,
            rateLimitUtilization: approximation.rateLimitUtilization,
            costBudget: approximation.costBudget,
            usesApproximation: true
        )
    }
}

struct HarnTriggerQueueDepth: Identifiable, Equatable {
    let key: String
    let depth: Int

    var id: String { key }
}

struct HarnTriggerRateLimitUtilization: Equatable {
    let windowSeconds: Int?
    let count: Int?
    let limit: Int?
    let isApproximate: Bool
}

struct HarnTriggerCostBudget: Equatable {
    let limitUSD: Double?
    let usedUSD: Double?
    let isApproximate: Bool
}

struct HarnTriggerFlowControlApproximation: Equatable {
    let queueDepthByKey: [HarnTriggerQueueDepth]?
    let rateLimitUtilization: HarnTriggerRateLimitUtilization?
    let costBudget: HarnTriggerCostBudget?
}

struct HarnDispatchRun: Identifiable, Equatable {
    let id: String
    let status: String
    let kind: String
    let triggerId: String
    let eventId: String
    let traceID: String?
    let runPath: String?
    let occurredAtMs: Int64?
    let attempt: Int?
    let replayOfEventId: String?
    let error: String?
    let resultSummary: String?
    let rawJSON: String
    /// The part of the result written for a person; nil when it is only data.
    var readableResult: String?

    var timestampText: String {
        guard let occurredAtMs else { return "Unknown" }
        let date = Date(timeIntervalSince1970: TimeInterval(occurredAtMs) / 1000)
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

struct HarnDlqAttempt: Identifiable, Equatable {
    let id: String
    let attempt: Int
    let at: String
    let status: String
    let error: String?
}

struct HarnDlqEntry: Identifiable, Equatable {
    let id: String
    let eventId: String
    let triggerId: String
    let provider: String
    let kind: String
    let state: String
    let error: String
    let errorClass: String
    let receivedAt: String?
    let attemptCount: Int
    let payloadPretty: String
    let eventPretty: String
    let retryHistory: [HarnDlqAttempt]
    let rawJSON: String

    var timestampText: String {
        guard let receivedAt else { return "Unknown" }
        let formatter = ISO8601DateFormatter()
        guard let date = formatter.date(from: receivedAt) else { return receivedAt }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    /// Best-effort wall-clock timestamp for the failure. Falls back to the
    /// most recent retry attempt when the event-level `received_at` is
    /// missing — Harn 0.8.x writes envelope timestamps but older releases or
    /// synthesized fixtures can omit them.
    var occurredAt: Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let receivedAt, let date = formatter.date(from: receivedAt) ?? ISO8601DateFormatter().date(from: receivedAt) {
            return date
        }
        return retryHistory
            .compactMap { ISO8601DateFormatter().date(from: $0.at) }
            .max()
    }
}

struct HarnStrandedEnvelope: Identifiable, Equatable {
    let inboxOffset: Int64
    let eventId: String
    let triggerId: String?
    let bindingVersion: Int?
    let provider: String
    let kind: String
    let receivedAt: String?
    let rawJSON: String

    var id: String { eventId }

    var timestampText: String {
        guard let receivedAt else { return "Unknown" }
        let formatter = ISO8601DateFormatter()
        guard let date = formatter.date(from: receivedAt) else { return receivedAt }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

struct HarnWorkerQueueSummary: Identifiable, Equatable {
    let queue: String
    let ready: Int
    let inFlight: Int
    let rawJSON: String

    var id: String { queue }
}

struct HarnSemanticVersion: Comparable, Equatable {
    let major: Int
    let minor: Int
    let patch: Int

    var text: String { "\(major).\(minor).\(patch)" }

    static func < (lhs: HarnSemanticVersion, rhs: HarnSemanticVersion) -> Bool {
        if lhs.major != rhs.major {
            return lhs.major < rhs.major
        }
        if lhs.minor != rhs.minor {
            return lhs.minor < rhs.minor
        }
        return lhs.patch < rhs.patch
    }

    static func parse(from text: String) -> HarnSemanticVersion? {
        let pattern = #"(\d+)\.(\d+)\.(\d+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard
            let match = regex.firstMatch(in: text, range: nsRange),
            match.numberOfRanges == 4,
            let major = intCapture(match.range(at: 1), in: text),
            let minor = intCapture(match.range(at: 2), in: text),
            let patch = intCapture(match.range(at: 3), in: text)
        else {
            return nil
        }
        return HarnSemanticVersion(major: major, minor: minor, patch: patch)
    }

    private static func intCapture(_ range: NSRange, in text: String) -> Int? {
        guard
            let swiftRange = Range(range, in: text),
            let value = Int(text[swiftRange])
        else {
            return nil
        }
        return value
    }
}

enum HarnCLIOutputMode: Equatable {
    case unresolved
    case json(version: HarnSemanticVersion?)
    case legacy(version: HarnSemanticVersion?)
}

struct HarnSidebarInspectResult {
    let snapshotStatus: String?
    let bind: String?
    let triggers: [HarnTriggerSummary]
    let runs: [HarnDispatchRun]
    let providesRuns: Bool
}

struct HarnSidebarDlqResult {
    let entries: [HarnDlqEntry]
}

struct HarnSidebarQueueResult {
    let strandedEnvelopes: [HarnStrandedEnvelope]
    let workerQueues: [HarnWorkerQueueSummary]
}

struct HarnSidebarReplayResult {
    let bindingId: String
    let bindingVersion: Int?
    let eventId: String
    let status: String
    let replayOfEventId: String?
    let dlqEntryId: String?
    let error: String?
    let resultSummary: String?
    let rawJSON: String
    /// The part of the result written for a person; nil when it is only data.
    var readableResult: String?

    var asRun: HarnDispatchRun {
        HarnDispatchRun(
            id: [eventId, replayOfEventId, "replay"].compactMap { $0 }.joined(separator: ":"),
            status: status,
            kind: status == "failed" ? "dispatch_failed" : "dispatch_succeeded",
            triggerId: bindingId,
            eventId: eventId,
            traceID: nil,
            runPath: nil,
            occurredAtMs: nil,
            attempt: nil,
            replayOfEventId: replayOfEventId,
            error: error,
            resultSummary: resultSummary,
            rawJSON: rawJSON,
            readableResult: readableResult
        )
    }
}

extension Optional where Wrapped == String {
    var nilIfDash: String? {
        switch self?.trimmingCharacters(in: .whitespacesAndNewlines) {
        case nil, "", "-":
            return nil
        case let value?:
            return value
        }
    }
}

extension HarnTriggerSummary {
    func withMergedFlowControl(_ approximation: HarnTriggerFlowControlApproximation?) -> HarnTriggerSummary {
        let mergedFlowControl: HarnTriggerFlowControl? = if let flowControl {
            flowControl.mergingApproximation(approximation)
        } else if let approximation {
            HarnTriggerFlowControl.approximationOnly(approximation)
        } else {
            nil
        }

        return HarnTriggerSummary(
            id: id,
            provider: provider,
            kind: kind,
            state: state,
            version: version,
            handlerKind: handlerKind,
            received: received,
            dispatched: dispatched,
            failed: failed,
            dlq: dlq,
            inFlight: inFlight,
            lastReceivedMs: lastReceivedMs,
            flowControl: mergedFlowControl,
            rawJSON: rawJSON
        )
    }
}
