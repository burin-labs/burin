import XCTest
import BurinCore
@testable import BurinApp

@MainActor
final class GhostTextTelemetryTests: XCTestCase {
    func testTelemetryTracksAcceptanceLatencyAndTimeouts() {
        let telemetry = GhostTextTelemetry()

        telemetry.recordRequest()
        telemetry.recordModelResult(GhostTextModelTelemetryResult(
            suggestion: "42",
            usage: .noInference,
            latencyMs: 18,
            timedOut: false
        ))
        telemetry.recordAcceptance()
        telemetry.recordNextEditShown(latencyMs: 0)
        telemetry.recordNextEditAcceptance()
        telemetry.recordRequest()
        telemetry.recordModelResult(GhostTextModelTelemetryResult(
            suggestion: nil,
            usage: nil,
            latencyMs: 200,
            timedOut: true
        ))

        let stats = telemetry.snapshot
        XCTAssertEqual(stats.requestCount, 2)
        XCTAssertEqual(stats.modelRequestCount, 2)
        XCTAssertEqual(stats.shownCount, 1)
        XCTAssertEqual(stats.acceptedCount, 1)
        XCTAssertEqual(stats.nextEditShownCount, 1)
        XCTAssertEqual(stats.nextEditAcceptedCount, 1)
        XCTAssertEqual(stats.timeoutCount, 1)
        XCTAssertEqual(stats.acceptanceRate, 1)
        XCTAssertEqual(stats.nextEditAcceptanceRate, 1)
        XCTAssertEqual(Int(stats.averageLatencyMs.rounded()), 109)
        XCTAssertEqual(stats.unreportedCompletions, 1)
        XCTAssertNil(stats.costPerThousandCompletionsUSD)
    }

    func testRetainsMeasuredSubtotalEvenWhenSuggestionIsNotShown() {
        let telemetry = GhostTextTelemetry()
        telemetry.recordModelResult(.init(
            suggestion: nil,
            usage: .init(
                inputTokens: 1000, outputTokens: 4, cacheReadTokens: 100, cacheWriteTokens: 0,
                costUSD: 0.0001449, knownCostUSD: 0.0001449, providerCallCount: 1,
                unpricedCalls: 0, usageUnknownCalls: 0, accountingStatus: .reported
            ), latencyMs: 1, timedOut: false
        ))
        XCTAssertEqual(telemetry.snapshot.knownCostUSD, 0.0001449)
        XCTAssertEqual(telemetry.snapshot.shownCount, 0)
        telemetry.recordCacheHit(latencyMs: 0)
        XCTAssertEqual(telemetry.snapshot.costPerThousandCompletionsUSD!, 0.1449, accuracy: 1e-9)
    }

    func testPartialCostCannotBecomeCompleteEvenWithNumericAmount() {
        let telemetry = GhostTextTelemetry()
        telemetry.recordModelResult(.init(
            suggestion: "42",
            usage: .init(
                inputTokens: 1000, outputTokens: 4, cacheReadTokens: 0, cacheWriteTokens: 0,
                costUSD: 0.01, knownCostUSD: 0.01, providerCallCount: 1,
                unpricedCalls: 1, usageUnknownCalls: 0, accountingStatus: .partial
            ), latencyMs: 1, timedOut: false
        ))
        XCTAssertEqual(telemetry.snapshot.knownCostUSD, 0.01)
        XCTAssertEqual(telemetry.snapshot.unpricedCalls, 1)
        XCTAssertNil(telemetry.snapshot.costPerThousandCompletionsUSD)
    }
}
