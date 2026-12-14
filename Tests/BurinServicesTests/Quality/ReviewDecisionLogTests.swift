import XCTest
import BurinServices

final class ReviewDecisionLogTests: XCTestCase {
    func testReviewDecisionLogRoundTrip() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-review-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let filePath = root.appendingPathComponent("src/a.swift").path

        let log = ReviewDecisionLog()
        await log.record(filePath: filePath, toolName: "write_file", decision: .accepted, tally: .init(accepted: 2, rejected: 0, total: 2))
        await log.record(filePath: filePath, toolName: "write_file", decision: .partial, tally: .init(accepted: 1, rejected: 1, total: 2))

        let records = await log.recentDecisions(projectRoot: root.path)
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records.first?.decision, .accepted)
        XCTAssertEqual(records.last?.decision, .partial)
        XCTAssertEqual(records.last?.acceptedHunks, 1)
        XCTAssertEqual(records.last?.rejectedHunks, 1)
        XCTAssertEqual(records.first?.filePath, "src/a.swift")
    }

    func testReviewDecisionLogWithoutProjectRootIsNoOp() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-review-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = ReviewDecisionLog()
        await log.record(filePath: root.appendingPathComponent("src/a.swift").path, toolName: "write_file", decision: .rejected, tally: .init(accepted: 0, rejected: 1, total: 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".burin").path))
    }
}
