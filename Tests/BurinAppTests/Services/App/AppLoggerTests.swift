import XCTest
@testable import BurinApp

final class AppLoggerTests: XCTestCase {
    func testAFullLogMovesAsideAndReplacesTheOneBefore() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("app-logger-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Every line is longer than one byte, so each one finds a full file.
        let logger = AppLogger(directory: directory, maximumBytes: 1)
        for event in ["first", "second", "third"] { logger.info(event) }
        logger.flush()

        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        XCTAssertEqual(files, ["burin.jsonl", "burin.old.jsonl"])
        XCTAssertEqual(try events(in: directory, "burin.jsonl"), ["third"])
        XCTAssertEqual(try events(in: directory, "burin.old.jsonl"), ["second"])
    }

    func testALogBelowTheLimitKeepsEveryLine() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("app-logger-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let logger = AppLogger(directory: directory)
        for event in ["first", "second"] { logger.info(event) }
        logger.flush()

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["burin.jsonl"])
        XCTAssertEqual(try events(in: directory, "burin.jsonl"), ["first", "second"])
    }

    private func events(in directory: URL, _ name: String) throws -> [String] {
        try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
            .split(separator: "\n")
            .map { try JSONDecoder().decode(LogEntry.self, from: Data($0.utf8)).event }
    }
}
