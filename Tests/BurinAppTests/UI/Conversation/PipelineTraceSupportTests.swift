import XCTest
@testable import BurinApp

final class PipelineTraceSupportTests: XCTestCase {
    func testSimplifiedSpanLabelMapsKnownOperations() {
        // `read_file` is renamed to "Look" via ToolPresentation.
        XCTAssertEqual(simplifiedSpanLabel("read_file"), "Look")
        XCTAssertEqual(simplifiedSpanLabel("run_command"), "Run command")
        XCTAssertEqual(simplifiedSpanLabel("host.project.mcp_config"), "Load MCP configuration")
    }

    func testHumanizeIdentifierPreservesKnownAcronyms() {
        XCTAssertEqual(humanizeIdentifier("llm_api_call"), "LLM API Call")
        XCTAssertEqual(humanizeIdentifier("mcp_server_url"), "MCP Server URL")
    }

    func testFormatDurationHandlesMillisecondsSecondsAndMinutes() {
        XCTAssertEqual(formatDuration(0.125), "125ms")
        XCTAssertEqual(formatDuration(12.3), "12.3s")
        XCTAssertEqual(formatDuration(125), "2m 5s")
        XCTAssertEqual(formatDuration(3_725), "1h 2m")
        XCTAssertEqual(ElapsedTime.compact(seconds: 222), "3m 42s")
    }

    func testFormatCompactTokenCountUsesAbbreviations() {
        XCTAssertEqual(formatCompactTokenCount(950), "950")
        XCTAssertEqual(formatCompactTokenCount(1500), "1.5K")
    }
}
