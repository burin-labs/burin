import XCTest
@testable import BurinApp

@MainActor
final class HarnLogStreamTests: XCTestCase {

    override func setUp() async throws {
        HarnLogStream.shared.clear()
    }

    func testAppendStoresEntries() {
        HarnLogStream.shared.append(source: .vmStderr, level: .info, message: "hello")
        XCTAssertEqual(HarnLogStream.shared.entries.count, 1)
        XCTAssertEqual(HarnLogStream.shared.entries.first?.message, "hello")
    }

    func testAppendIgnoresEmptyMessages() {
        HarnLogStream.shared.append(source: .vmStderr, level: .info, message: "")
        HarnLogStream.shared.append(source: .vmStderr, level: .info, message: "   \n  ")
        XCTAssertEqual(HarnLogStream.shared.entries.count, 0)
    }

    func testFanInAcrossSources() {
        let id = UUID()
        HarnLogStream.shared.append(source: .vmStderr, level: .error, message: "stderr line")
        HarnLogStream.shared.append(
            sessionId: id,
            source: .burinLogger("agent"),
            level: .info,
            message: "log line"
        )
        HarnLogStream.shared.append(
            sessionId: id,
            source: .dapOutput("telemetry"),
            level: .info,
            message: "{\"model\":\"x\"}"
        )
        XCTAssertEqual(HarnLogStream.shared.entries.count, 3)
        XCTAssertEqual(HarnLogStream.shared.entries.last?.sessionId, id)
    }

    func testRingBufferEvictsOverCapacity() {
        let stream = HarnLogStream(capacity: 3)
        for i in 0..<5 {
            stream.append(source: .vmStderr, message: "msg-\(i)")
        }

        XCTAssertEqual(stream.entries.map(\.message), ["msg-2", "msg-3", "msg-4"])
    }

    func testClearEmptiesEntries() {
        HarnLogStream.shared.append(source: .vmStderr, message: "one")
        HarnLogStream.shared.append(source: .vmStderr, message: "two")
        HarnLogStream.shared.clear()
        XCTAssertTrue(HarnLogStream.shared.entries.isEmpty)
    }
}
