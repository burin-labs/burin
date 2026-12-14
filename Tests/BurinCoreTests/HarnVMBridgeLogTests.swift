import Foundation
import XCTest

final class HarnVMBridgeLogTests: XCTestCase {
    func testPartialRequestWaitsForNewlineThenBecomesAvailable() throws {
        try withLog { log in
            let record = #"{"jsonrpc":"2.0","id":17,"method":"session/prompt"}"#
            let bytes = Data(record.utf8)
            try bytes.prefix(12).write(to: log)
            XCTAssertTrue(try readFakeHarnLog(in: log).isEmpty)

            let writer = try FileHandle(forWritingTo: log)
            defer { try? writer.close() }
            try writer.seekToEnd()
            try writer.write(contentsOf: bytes.dropFirst(12))
            XCTAssertTrue(try readFakeHarnLog(in: log).isEmpty, "JSON alone does not publish a record")
            try writer.write(contentsOf: Data([0x0A]))
            let records = try readFakeHarnLog(in: log)
            XCTAssertEqual(records.count, 1)
            XCTAssertEqual(records.first?["method"] as? String, "session/prompt")
            XCTAssertEqual(records.first?["id"] as? Int, 17)
        }
    }

    func testCompletePrefixSurvivesPartialJSONAndUnicodeTail() throws {
        try withLog { log in
            let prefix = Data("{\"method\":\"initialize\",\"id\":1}\n".utf8)
            for tail in [Data("{\"method\":".utf8), Data([0xE2, 0x82])] {
                try (prefix + tail).write(to: log)
                let records = try readFakeHarnLog(in: log)
                XCTAssertEqual(records.count, 1)
                XCTAssertEqual(records.first?["method"] as? String, "initialize")
            }
        }
    }

    func testMalformedCompletedRecordIsRejected() throws {
        try withLog { log in
            try Data("{\"method\":\n".utf8).write(to: log)
            XCTAssertThrowsError(try readFakeHarnLog(in: log))
        }
    }

    func testCompletedNonObjectRecordsAreRejected() throws {
        try withLog { log in
            for record in ["[]", "null", "17", "\"text\""] {
                try Data((record + "\n").utf8).write(to: log)
                XCTAssertThrowsError(try readFakeHarnLog(in: log), record)
            }
        }
    }

    func testAbsentAndEmptyLogsHaveNoPublishedRecords() throws {
        try withLog { log in
            XCTAssertTrue(try readFakeHarnLog(in: log).isEmpty)
            try Data().write(to: log)
            XCTAssertTrue(try readFakeHarnLog(in: log).isEmpty)
        }
    }

    private func withLog(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory.appendingPathComponent("stdin.jsonl"))
    }
}
