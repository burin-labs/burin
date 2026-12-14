import XCTest
@testable import BurinCore

final class FileBlurbGenerationServiceTests: XCTestCase {
    func testUnreservedLocalUsageRecordsZeroCostOllamaReceipt() throws {
        let recorder = try UsageRecorder(path: nil)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let usage = UsageRecord(
            sessionId: "file-blurbs",
            projectRoot: "/repo",
            provider: "ollama",
            model: "devstral-small-2:24b",
            startedAtMs: now - 10,
            completedAtMs: now,
            firstTokenAtMs: nil,
            inputTokens: 42,
            outputTokens: 12,
            cacheReadTokens: 0,
            cacheWriteTokens: 0,
            costUsd: 0,
            traceId: nil
        )

        XCTAssertTrue(try FileBlurbGenerationService.recordUnreservedLocalUsage(
            usage,
            isLocal: true,
            recorder: recorder
        ))

        let rows = try recorder.summary(window: .all)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].provider, "ollama")
        XCTAssertEqual(rows[0].model, "devstral-small-2:24b")
        XCTAssertEqual(rows[0].calls, 1)
        XCTAssertEqual(rows[0].costUsd, 0)
    }

    func testUnreservedCloudUsageCannotBypassExhaustedBudget() throws {
        let recorder = try UsageRecorder(path: nil)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let usage = UsageRecord(
            sessionId: "file-blurbs",
            projectRoot: "/repo",
            provider: "openrouter",
            model: "gemini-flash",
            startedAtMs: now - 10,
            completedAtMs: now,
            firstTokenAtMs: nil,
            inputTokens: 42,
            outputTokens: 12,
            cacheReadTokens: 0,
            cacheWriteTokens: 0,
            costUsd: 0,
            traceId: nil
        )

        XCTAssertFalse(try FileBlurbGenerationService.recordUnreservedLocalUsage(
            usage,
            isLocal: false,
            recorder: recorder
        ))
        XCTAssertTrue(try recorder.summary(window: .all).isEmpty)
    }
}
