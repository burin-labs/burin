import Foundation
import XCTest
@testable import BurinCore

final class ToolPresentationRegistryTests: XCTestCase {
    func testCommandControlTitlesPreserveRuntimeDescriptions() {
        let wait = ToolPresentationRegistry.displayTitle(for: "wait_command", title: "wait_command", fallback: "Run")
        let poll = ToolPresentationRegistry.displayTitle(for: "poll_command", title: nil, fallback: "Run")
        XCTAssertEqual(wait, "Wait for command")
        XCTAssertEqual(poll, "Check command")
        XCTAssertEqual(ToolPresentationRegistry.displayTitle(for: "kill_command", title: "Stop build", fallback: "Run"), "Stop build")
        XCTAssertEqual(ToolSummarizer.summarizeInput(name: "wait_command", input: ["handle_id": "hto-1"]), "")
    }

    func testRawToolNamesReadAsProductWords() {
        XCTAssertEqual(ToolPresentationRegistry.displayTitle(for: "look", title: "look", fallback: "Read"), "Read")
        XCTAssertEqual(ToolPresentationRegistry.displayTitle(for: "read_file", title: nil, fallback: "Read"), "Read")
        XCTAssertEqual(ToolPresentationRegistry.displayTitle(for: "emit_plan", title: "emit_plan", fallback: "Tool"), "Made a plan")
        XCTAssertEqual(ToolPresentationRegistry.displayTitle(for: "look", title: "Reading the README", fallback: "Read"), "Reading the README")
        XCTAssertEqual(ToolPresentationRegistry.displayTitle(for: "mystery_tool", title: "mystery_tool", fallback: "Tool"), "mystery_tool")
    }

    func testEveryWireKindRetainsAUsableNativeStyle() {
        for kind in ACPToolKind.allCases {
            let style = ToolPresentationRegistry.presentation(for: kind)
            XCTAssertFalse(style.label.isEmpty)
            XCTAssertFalse(style.symbolName.isEmpty)
            XCTAssertFalse(style.glyph.isEmpty)
            XCTAssertEqual(style.colorHex.count, 6)
            XCTAssertTrue(style.colorHex.allSatisfy(\.isHexDigit))
            XCTAssertEqual(style.colorHex, style.colorHex.uppercased())
        }
        for kind in [ACPToolKind.edit, .delete, .move, .execute] {
            XCTAssertEqual(ToolPresentationRegistry.presentation(for: kind).verbosity, .expanded)
        }
        XCTAssertEqual(ToolPresentationRegistry.presentation(for: .delete).semanticColor, .destructive)
        XCTAssertEqual(ToolPresentationRegistry.presentation(for: .move).semanticColor, .destructive)
        XCTAssertEqual(ToolPresentationRegistry.presentation(for: .execute).semanticColor, .execute)
        XCTAssertEqual(ToolPresentationRegistry.presentation(for: .edit).semanticColor, .edit)
        for kind in [ACPToolKind.read, .search, .think, .fetch] {
            XCTAssertEqual(ToolPresentationRegistry.presentation(for: kind).semanticColor, .read)
        }
        for kind in [ACPToolKind.read, .search, .think, .fetch, .other] {
            XCTAssertEqual(ToolPresentationRegistry.presentation(for: kind).verbosity, .compact)
        }
    }

    func testWireKindWinsOverNameAndUnknownNamesStayUnknown() {
        let wire = ToolPresentationRegistry.presentation(for: "read_file", kind: .execute)
        XCTAssertEqual(wire, ToolPresentationRegistry.presentation(for: .execute))
        XCTAssertEqual(ToolPresentationRegistry.kind(forName: "unknown_tool"), .other)
        XCTAssertEqual(ToolPresentationRegistry.kind(forName: "edit"), .edit)
        XCTAssertEqual(ToolPresentationRegistry.kind(forName: "look"), .search)
    }

    func testDisplayAliasesAndFallbackWordsCannotSupplyPolicyFacts() {
        XCTAssertEqual(ToolPresentationRegistry.kind(forName: "write_file"), .edit)
        XCTAssertEqual(ToolPresentation.info(for: "run_test").words.present, "Testing")
        XCTAssertEqual(ToolPresentation.info(for: "Tool.get_file_outline").words.present, "Outlining")
        XCTAssertEqual(ToolPresentation.canonicalName("run_test"), "run")
        for name in ["run_test", "custom_writer", "mcp__fs__edit"] {
            guard case .failure(.unknownTool) = ToolPolicy.facts(for: name) else {
                return XCTFail("display knowledge must not authorize \(name)")
            }
        }
        guard case .success(let facts) = ToolPolicy.facts(for: "Tool.Exec") else {
            return XCTFail("accepted invocation alias lost its canonical fact")
        }
        XCTAssertEqual(facts.sideEffect, .processExec)
        XCTAssertEqual(ToolPresentation.info(for: "edit").showsExpandedDetails, true)
        XCTAssertEqual(ToolPresentation.info(for: "computer").showsExpandedDetails, true)
    }

    func testNativeActionWordsCannotInventPolicyFacts() {
        for (name, action) in [("git_history", "Checking git history"), ("discover_tools", "Unlocking tools")] {
            XCTAssertEqual(ToolPresentation.info(for: name).actionLabel, action)
            guard case .failure(.unknownTool) = ToolPolicy.facts(for: name) else {
                return XCTFail("native display words authorized \(name)")
            }
        }
    }
}
