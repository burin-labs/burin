import XCTest
@testable import BurinApp

@MainActor
final class DebugManagerBreakpointTests: XCTestCase {

    private var tempProjectRoot: String!

    override func setUp() async throws {
        let dir = NSTemporaryDirectory().appending("burin-bp-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            atPath: dir,
            withIntermediateDirectories: true
        )
        tempProjectRoot = dir
        // Reset shared manager to a clean slate.
        DebugManager.shared.breakpoints = [:]
    }

    override func tearDown() async throws {
        if let root = tempProjectRoot {
            try? FileManager.default.removeItem(atPath: root)
        }
        DebugManager.shared.breakpoints = [:]
    }

    func testToggleAddsAndRemovesBreakpoint() {
        let path = "\(tempProjectRoot!)/file.harn"
        DebugManager.shared.toggleBreakpoint(
            filePath: path,
            line: 5,
            projectRoot: tempProjectRoot
        )
        XCTAssertEqual(DebugManager.shared.breakpoints[path]?.count, 1)
        XCTAssertEqual(DebugManager.shared.breakpoints[path]?.first?.line, 5)

        DebugManager.shared.toggleBreakpoint(
            filePath: path,
            line: 5,
            projectRoot: tempProjectRoot
        )
        XCTAssertNil(DebugManager.shared.breakpoints[path])
    }

    func testTogglePersistsToJSON() throws {
        let path = "\(tempProjectRoot!)/file.harn"
        DebugManager.shared.toggleBreakpoint(
            filePath: path,
            line: 7,
            projectRoot: tempProjectRoot
        )
        let url = URL(fileURLWithPath: tempProjectRoot)
            .appendingPathComponent(".burin/breakpoints.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        let data = try Data(contentsOf: url)
        let json = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: [[String: Any]]]
        )
        XCTAssertEqual(json[path]?.first?["line"] as? Int, 7)
    }

    func testRestoreReadsBackPersistedBreakpoints() {
        let path = "\(tempProjectRoot!)/file.harn"
        DebugManager.shared.toggleBreakpoint(
            filePath: path,
            line: 11,
            projectRoot: tempProjectRoot
        )
        DebugManager.shared.breakpoints = [:]
        DebugManager.shared.restoreBreakpoints(projectRoot: tempProjectRoot)
        XCTAssertEqual(DebugManager.shared.breakpoints[path]?.first?.line, 11)
    }

    func testUpdateBreakpointSetsConditionAndLogMessage() {
        let path = "\(tempProjectRoot!)/file.harn"
        DebugManager.shared.updateBreakpoint(
            filePath: path,
            line: 3,
            condition: "x > 0",
            logMessage: "x={x}",
            projectRoot: tempProjectRoot
        )
        let bp = DebugManager.shared.breakpoints[path]?.first
        XCTAssertEqual(bp?.line, 3)
        XCTAssertEqual(bp?.condition, "x > 0")
        XCTAssertEqual(bp?.logMessage, "x={x}")

        DebugManager.shared.updateBreakpoint(
            filePath: path,
            line: 3,
            condition: "",
            logMessage: nil,
            projectRoot: tempProjectRoot
        )
        let bpAfter = DebugManager.shared.breakpoints[path]?.first
        XCTAssertNil(bpAfter?.condition)
        XCTAssertNil(bpAfter?.logMessage)
    }
}
