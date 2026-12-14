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

    func testExtractThinkContentSeparatesThinkingAndOutput() {
        let result = extractThinkContent("Before<think>Hidden thoughts</think>After")
        XCTAssertEqual(result.think, "Hidden thoughts")
        XCTAssertEqual(result.output, "BeforeAfter")
    }

    func testCallDraftExtractionAndStrippingHandleEmbeddedToolCall() {
        // The new fenceless TypeScript call contract: the draft is a
        // top-of-line function call, e.g. `read({ path: "foo" })`. The UI
        // extracts the call expression itself and strips it from the
        // narration so the preview can show both separately.
        let text = """
        Draft text
        read({ path: "Sources/Foo.swift" })
        Final answer
        """

        XCTAssertEqual(
            extractCallDraft(from: text),
            "read({ path: \"Sources/Foo.swift\" })"
        )
        XCTAssertEqual(stripCallDraft(from: text), "Draft text\n\nFinal answer")
    }

    func testCallDraftExtractionHandlesMultilineObjectLiteralWithTemplateBody() {
        let text = """
        I will scaffold the test file now.
        edit({
            action: "create",
            path: "a.go",
            content: `package a

        func Foo() {}
        `
        })
        That should compile.
        """
        let draft = extractCallDraft(from: text)
        XCTAssertNotNil(draft)
        XCTAssertTrue(draft!.hasPrefix("edit("))
        XCTAssertTrue(draft!.contains("content: `"))
        XCTAssertTrue(draft!.hasSuffix("})"))

        let stripped = stripCallDraft(from: text)
        XCTAssertTrue(stripped.contains("I will scaffold"))
        XCTAssertTrue(stripped.contains("That should compile."))
        XCTAssertFalse(stripped.contains("edit({"))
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
