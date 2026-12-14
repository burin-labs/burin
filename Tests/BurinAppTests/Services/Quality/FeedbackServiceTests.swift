import XCTest
@testable import BurinApp
@testable import BurinCore

/// Existence, size, and modification date of the developer's real feedback
/// corpus. Deliberately never reads the file's contents: the invariant under
/// test is that these tests do not touch `~/.burin/feedback.jsonl` at all.
private struct RealCorpusFingerprint: Equatable {
    let exists: Bool
    let size: Int64
    let modified: Date?

    init(path: String) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        self.exists = FileManager.default.fileExists(atPath: path)
        self.size = (attributes?[.size] as? NSNumber)?.int64Value ?? -1
        self.modified = attributes?[.modificationDate] as? Date
    }
}

@MainActor
final class FeedbackServiceTests: XCTestCase {

    /// A log path inside a fresh temporary directory removed at teardown.
    /// Never `~/.burin`.
    private func temporaryLogPath(_ name: String = "feedback.jsonl") throws -> String {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("FeedbackServiceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory.appendingPathComponent(name).path
    }

    private func makeFeedbackInput(
        rating: FeedbackRating,
        conversationId: String
    ) -> FeedbackService.FeedbackInput {
        FeedbackService.FeedbackInput(
            rating: rating,
            comment: "",
            conversationId: conversationId,
            modelId: "test-model",
            messageCount: 1,
            tokenEstimate: 10,
            canonicalEventId: nil
        )
    }

    // MARK: - ConversationFeedback Model

    func testFeedbackModelCreation() {
        let feedback = ConversationFeedback(
            conversationId: "conv-123",
            rating: .good,
            comment: "Great response",
            modelId: "claude-sonnet-4-6",
            messageCount: 10,
            tokenEstimate: 5000
        )

        XCTAssertEqual(feedback.rating, .good)
        XCTAssertEqual(feedback.conversationId, "conv-123")
        XCTAssertEqual(feedback.comment, "Great response")
        XCTAssertEqual(feedback.modelId, "claude-sonnet-4-6")
        XCTAssertEqual(feedback.messageCount, 10)
    }

    func testFeedbackCodableRoundTrip() throws {
        let feedback = ConversationFeedback(
            conversationId: "conv-456",
            rating: .bad,
            comment: "Hallucinated a function",
            modelId: "gpt-4o",
            messageCount: 5,
            tokenEstimate: 2000
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(feedback)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(ConversationFeedback.self, from: data)

        XCTAssertEqual(decoded.rating, .bad)
        XCTAssertEqual(decoded.conversationId, "conv-456")
        XCTAssertEqual(decoded.comment, "Hallucinated a function")
        XCTAssertEqual(decoded.modelId, "gpt-4o")
    }

    // MARK: - FeedbackRating

    // MARK: - Log Path Isolation

    /// The falsifier for #6328. Recording feedback must land in the injected
    /// log and leave the developer's real `~/.burin/feedback.jsonl` untouched.
    func testRecordWritesInjectedLogAndLeavesRealCorpusUntouched() throws {
        let realPath = FeedbackService.defaultLogPath()
        let before = RealCorpusFingerprint(path: realPath)

        let logPath = try temporaryLogPath()
        let service = FeedbackService(logPath: logPath)

        XCTAssertEqual(service.logPath, logPath, "Service must use the injected log path")
        XCTAssertNotEqual(service.logPath, realPath)
        XCTAssertTrue(service.feedbackLog.isEmpty, "A fresh temporary log starts empty")

        service.record(makeFeedbackInput(rating: .good, conversationId: "conv-isolated"))

        // Checked before any assertion that can throw, so the corpus claim is
        // always evaluated once a write has happened.
        XCTAssertEqual(
            RealCorpusFingerprint(path: realPath),
            before,
            "Recording feedback must not create, truncate, or append to \(realPath)"
        )

        let written = try String(contentsOfFile: logPath, encoding: .utf8)
        let lines = written.components(separatedBy: .newlines).filter { !$0.isEmpty }
        XCTAssertEqual(lines.count, 1, "Exactly one JSONL entry should be appended")
        XCTAssertTrue(lines[0].contains("conv-isolated"))
        XCTAssertEqual(service.feedbackLog.count, 1)
    }

    /// The production call path is unchanged: the default is still the real
    /// `~/.burin/feedback.jsonl`. Asserted on the pure path function so the
    /// test never opens the corpus.
    func testDefaultLogPathIsTheRealBurinFeedbackLog() {
        XCTAssertEqual(
            FeedbackService.defaultLogPath(),
            BurinPlatformPaths.burinFile("feedback.jsonl")
        )
    }

    /// A service reads back exactly the entries in its own log file.
    func testLoadsExistingEntriesFromInjectedLog() throws {
        let logPath = try temporaryLogPath()
        let seeder = FeedbackService(logPath: logPath)
        seeder.record(makeFeedbackInput(rating: .good, conversationId: "conv-a"))
        seeder.record(makeFeedbackInput(rating: .bad, conversationId: "conv-b"))

        let reloaded = FeedbackService(logPath: logPath)
        XCTAssertEqual(reloaded.feedbackLog.count, 2)
        XCTAssertEqual(reloaded.feedbackLog.map(\.conversationId), ["conv-a", "conv-b"])
    }

    /// A malformed line is skipped without discarding the valid entries.
    func testMalformedLinesAreSkipped() throws {
        let logPath = try temporaryLogPath()
        let seeder = FeedbackService(logPath: logPath)
        seeder.record(makeFeedbackInput(rating: .good, conversationId: "conv-valid"))

        let existing = try String(contentsOfFile: logPath, encoding: .utf8)
        try (existing + "{ not json }\n").write(
            toFile: logPath,
            atomically: true,
            encoding: .utf8
        )

        let reloaded = FeedbackService(logPath: logPath)
        XCTAssertEqual(reloaded.feedbackLog.count, 1)
        XCTAssertEqual(reloaded.feedbackLog[0].conversationId, "conv-valid")
    }

    /// A missing log file is an empty log, not a failure.
    func testMissingLogFileLoadsEmpty() throws {
        let service = FeedbackService(logPath: try temporaryLogPath("does-not-exist.jsonl"))
        XCTAssertTrue(service.feedbackLog.isEmpty)
        XCTAssertEqual(service.satisfactionRate, 0)
    }

    // MARK: - Statistics

    func testSatisfactionRate() throws {
        let service = FeedbackService(logPath: try temporaryLogPath())
        XCTAssertEqual(service.satisfactionRate, 0, "An empty log has no satisfaction rate")

        service.record(makeFeedbackInput(rating: .good, conversationId: "conv-1"))
        service.record(makeFeedbackInput(rating: .good, conversationId: "conv-2"))
        service.record(makeFeedbackInput(rating: .good, conversationId: "conv-3"))
        service.record(makeFeedbackInput(rating: .bad, conversationId: "conv-4"))

        XCTAssertEqual(service.goodCount, 3)
        XCTAssertEqual(service.badCount, 1)
        XCTAssertEqual(service.satisfactionRate, 75, accuracy: 0.001)
    }

    // MARK: - Recent Summary

    func testRecentSummaryFormat() throws {
        let service = FeedbackService(logPath: try temporaryLogPath())
        service.record(makeFeedbackInput(rating: .good, conversationId: "conv-summary"))

        let summary = service.recentSummary()
        XCTAssertTrue(summary.contains("Feedback log"))
        XCTAssertTrue(summary.contains("satisfaction"))
        XCTAssertTrue(summary.contains("1 total"))
        XCTAssertTrue(summary.contains("100% satisfaction"))
    }

    // MARK: - JSONL Format

    func testJSONLRoundTrip() throws {
        // Verify we can encode to a single JSON line
        let feedback = ConversationFeedback(
            conversationId: "test",
            rating: .good,
            modelId: "test-model",
            messageCount: 3,
            tokenEstimate: 1000
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(feedback)
        let jsonStr = String(data: data, encoding: .utf8)!

        // Should be a single line (no newlines in JSON)
        XCTAssertFalse(jsonStr.contains("\n"), "JSONL entry should be single line")

        // Should be decodable
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(ConversationFeedback.self, from: data)
        XCTAssertEqual(decoded.conversationId, "test")
    }
}
