//
//  GhostTextTelemetry.swift
//  burin
//
//  Session telemetry for inline completions.
//

import Foundation
import BurinCore

struct GhostTextTelemetrySnapshot: Equatable {
    var requestCount: Int = 0
    var cacheHitCount: Int = 0
    var modelRequestCount: Int = 0
    var shownCount: Int = 0
    var acceptedCount: Int = 0
    var nextEditShownCount: Int = 0
    var nextEditAcceptedCount: Int = 0
    var timeoutCount: Int = 0
    var totalLatencyMs: Double = 0
    var maxLatencyMs: Double = 0
    var knownCostUSD: Double = 0
    var unpricedCalls: Int = 0
    var usageUnknownCalls: Int = 0
    var unreportedCompletions: Int = 0

    var acceptanceRate: Double {
        guard shownCount > 0 else { return 0 }
        return Double(acceptedCount) / Double(shownCount)
    }

    var nextEditAcceptanceRate: Double {
        guard nextEditShownCount > 0 else { return 0 }
        return Double(nextEditAcceptedCount) / Double(nextEditShownCount)
    }

    var averageLatencyMs: Double {
        guard requestCount > 0 else { return 0 }
        return totalLatencyMs / Double(requestCount)
    }

    var completeCostUSD: Double? {
        guard unpricedCalls == 0, usageUnknownCalls == 0, unreportedCompletions == 0 else { return nil }
        return knownCostUSD
    }

    var costPerThousandCompletionsUSD: Double? {
        guard let cost = completeCostUSD else { return nil }
        guard shownCount > 0 else { return nil }
        return cost / Double(shownCount) * 1_000
    }
}

struct GhostTextModelTelemetryResult {
    let suggestion: String?
    let usage: InlineCompletionUsage?
    let latencyMs: Double
    let timedOut: Bool
}

@MainActor
final class GhostTextTelemetry: ObservableObject {
    static let shared = GhostTextTelemetry()

    @Published private(set) var snapshot = GhostTextTelemetrySnapshot()

    func recordRequest() {
        snapshot.requestCount += 1
    }

    func recordCacheHit(latencyMs: Double) {
        snapshot.cacheHitCount += 1
        recordDisplayedCompletion(latencyMs: latencyMs)
    }

    func recordModelResult(_ result: GhostTextModelTelemetryResult) {
        snapshot.modelRequestCount += 1
        if let usage = result.usage {
            snapshot.knownCostUSD += usage.knownCostUSD
            snapshot.unpricedCalls += usage.unpricedCalls
            snapshot.usageUnknownCalls += usage.usageUnknownCalls
            if usage.completeCostUSD == nil && usage.unpricedCalls == 0 && usage.usageUnknownCalls == 0 {
                snapshot.unreportedCompletions += 1
            }
        } else {
            snapshot.unreportedCompletions += 1
        }
        if result.timedOut {
            snapshot.timeoutCount += 1
            recordLatency(result.latencyMs)
            return
        }

        if let suggestion = result.suggestion, !suggestion.isEmpty {
            recordDisplayedCompletion(latencyMs: result.latencyMs)
        } else {
            recordLatency(result.latencyMs)
        }
    }

    func recordAcceptance() {
        snapshot.acceptedCount += 1
    }

    func recordNextEditShown(latencyMs: Double) {
        snapshot.nextEditShownCount += 1
        recordLatency(latencyMs)
    }

    func recordNextEditAcceptance() {
        snapshot.nextEditAcceptedCount += 1
    }

    func reset() {
        snapshot = GhostTextTelemetrySnapshot()
    }

    private func recordDisplayedCompletion(latencyMs: Double) {
        snapshot.shownCount += 1
        recordLatency(latencyMs)
    }

    private func recordLatency(_ latencyMs: Double) {
        snapshot.totalLatencyMs += latencyMs
        snapshot.maxLatencyMs = max(snapshot.maxLatencyMs, latencyMs)
    }

}
