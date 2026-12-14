import XCTest
@testable import BurinCore

final class UsageRecorderTests: XCTestCase {

    private func makeInMemory() throws -> UsageRecorder {
        try UsageRecorder(path: nil)
    }

    private func sample(
        sessionId: String = "sess-1",
        model: String = "claude-haiku-4-5",
        startedAt: Int64,
        completedAt: Int64,
        firstToken: Int64? = nil,
        cost: Double = 0.01
    ) -> UsageRecord {
        UsageRecord(
            sessionId: sessionId,
            projectRoot: "/repo",
            provider: "anthropic",
            model: model,
            startedAtMs: startedAt,
            completedAtMs: completedAt,
            firstTokenAtMs: firstToken,
            inputTokens: 1000,
            outputTokens: 200,
            cacheReadTokens: 0,
            cacheWriteTokens: 0,
            costUsd: cost,
            traceId: nil
        )
    }

    func testRecordRoundTripsThroughSummary() throws {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let recorder = try makeInMemory()
        try recorder.record(sample(startedAt: now - 5_000, completedAt: now, firstToken: now - 4_500))
        let rows = try recorder.summary(window: .last24h)
        XCTAssertEqual(rows.count, 1)
        let row = rows[0]
        XCTAssertEqual(row.model, "claude-haiku-4-5")
        XCTAssertEqual(row.calls, 1)
        XCTAssertEqual(row.inputTokens, 1000)
        XCTAssertEqual(row.outputTokens, 200)
        XCTAssertEqual(row.costUsd, 0.01, accuracy: 0.0001)
        XCTAssertNotNil(row.p50TtftMs)
    }

    func testLargeTokenCountsSurviveWriteAndSummaryWithout32BitTruncation() throws {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let recorder = try makeInMemory()
        // Above Int32.max (2_147_483_647): the old `sqlite3_bind_int(_, Int32(_))`
        // would TRAP on write, and the `sqlite3_column_int` read would truncate
        // the SUM to its low 32 bits.
        let big = 3_000_000_000
        let record = UsageRecord(
            sessionId: "big",
            projectRoot: "/tmp",
            provider: "anthropic",
            model: "claude-opus-4-8",
            startedAtMs: now - 1_000,
            completedAtMs: now,
            firstTokenAtMs: now - 500,
            inputTokens: big,
            outputTokens: big + 1,
            cacheReadTokens: big + 2,
            cacheWriteTokens: big + 3,
            costUsd: 1.23,
            traceId: nil
        )
        try recorder.record(record)
        let rows = try recorder.summary(window: .all)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].inputTokens, big)
        XCTAssertEqual(rows[0].outputTokens, big + 1)
        XCTAssertEqual(rows[0].cacheReadTokens, big + 2)
        XCTAssertEqual(rows[0].cacheWriteTokens, big + 3)
    }

    func testSummaryWindowFiltersOldEntries() throws {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let recorder = try makeInMemory()
        try recorder.record(sample(startedAt: now - 60 * 24 * 3_600_000, completedAt: now - 60 * 24 * 3_600_000 + 100))
        try recorder.record(sample(startedAt: now - 1_000, completedAt: now))
        XCTAssertEqual(try recorder.summary(window: .last24h).map(\.calls).reduce(0, +), 1)
        XCTAssertEqual(try recorder.summary(window: .all).map(\.calls).reduce(0, +), 2)
    }

    func testInsertOrReplaceByPrimaryKey() throws {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let recorder = try makeInMemory()
        let id = UUID().uuidString
        let first = UsageRecord(
            id: id,
            sessionId: "s",
            projectRoot: "/p",
            provider: "anthropic",
            model: "m",
            startedAtMs: now,
            completedAtMs: now + 100,
            firstTokenAtMs: nil,
            inputTokens: 100, outputTokens: 100,
            cacheReadTokens: 0, cacheWriteTokens: 0,
            costUsd: 0.01, traceId: nil
        )
        try recorder.record(first)
        try recorder.record(first) // duplicate id should not double-count
        XCTAssertEqual(try recorder.summary(window: .all).map(\.calls).reduce(0, +), 1)
    }

    func testTotalCostAggregatesAcrossModels() throws {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let recorder = try makeInMemory()
        try recorder.record(sample(model: "a", startedAt: now - 500, completedAt: now, cost: 0.05))
        try recorder.record(sample(model: "b", startedAt: now - 400, completedAt: now, cost: 0.07))
        XCTAssertEqual(try recorder.totalCost(window: .all), 0.12, accuracy: 0.0001)
    }

    func testUsageRecordExposesDurationAndTtft() {
        let r = sample(startedAt: 1_000, completedAt: 2_500, firstToken: 1_300)
        XCTAssertEqual(r.durationMs, 1_500)
        XCTAssertEqual(r.ttftMs, 300)
    }

    // Multi-session hardening: ~/.burin/usage.sqlite is shared across every
    // Burin session on a machine. Two recorders pointing at the SAME file model
    // two concurrent sessions; with WAL + busy_timeout both writers land their
    // rows instead of one throwing "database is locked" and silently dropping
    // telemetry. Without the pragmas this interleaving can surface SQLITE_BUSY.
    func testConcurrentRecordersOnSameFileBothPersist() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("usage-multisession-\(UUID().uuidString)", isDirectory: true)
        let path = dir.appendingPathComponent("usage.sqlite")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionA = try UsageRecorder(path: path)
        let sessionB = try UsageRecorder(path: path)
        let now = Int64(Date().timeIntervalSince1970 * 1000)

        for index in 0..<10 {
            let offset = Int64(index)
            try sessionA.record(sample(
                sessionId: "A", model: "a",
                startedAt: now - 1_000 + offset, completedAt: now + offset, cost: 0.01
            ))
            try sessionB.record(sample(
                sessionId: "B", model: "b",
                startedAt: now - 1_000 + offset, completedAt: now + offset, cost: 0.02
            ))
        }

        // A reader sees both sessions' rows: 10 calls per model.
        let reader = try UsageRecorder(path: path)
        let rows = try reader.summary(window: .all).sorted { $0.model < $1.model }
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].model, "a")
        XCTAssertEqual(rows[0].calls, 10)
        XCTAssertEqual(rows[1].model, "b")
        XCTAssertEqual(rows[1].calls, 10)
    }

    func testFileBlurbBudgetStopsConcurrentAndUnmeasuredCalls() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-file-blurb-budget-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("usage.sqlite")
        let first = try UsageRecorder(path: path)
        let second = try UsageRecorder(path: path)
        let now = Date()
        let timestamp = Int64(now.timeIntervalSince1970 * 1000)

        let reservation = try XCTUnwrap(first.reserveFileBlurbBudget(
            projectRoot: "/repo", dailyCapUSD: 0.25, now: now
        ))
        XCTAssertNil(try second.reserveFileBlurbBudget(projectRoot: "/repo", dailyCapUSD: 0.25, now: now))

        try first.finishFileBlurbBudget(
            reservation,
            usage: sample(sessionId: "file-blurbs", startedAt: timestamp, completedAt: timestamp, cost: 0.20),
            accountingComplete: true
        )
        let remainder = try XCTUnwrap(second.reserveFileBlurbBudget(
            projectRoot: "/repo", dailyCapUSD: 0.25, now: now
        ))
        XCTAssertEqual(remainder.reservedUSD, 0.05, accuracy: 0.000001)
        try second.finishFileBlurbBudget(
            remainder,
            usage: sample(sessionId: "file-blurbs", startedAt: timestamp, completedAt: timestamp, cost: 0),
            accountingComplete: false
        )
        XCTAssertNil(try first.reserveFileBlurbBudget(projectRoot: "/repo", dailyCapUSD: 0.25, now: now))
    }
}
