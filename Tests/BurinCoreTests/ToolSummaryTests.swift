//
//  ToolSummaryTests.swift
//  BurinCoreTests
//
//  Tests for `ToolSummarizer` — one per ACPToolKind input rule, each output
//  rule variant, each error-category label, and the 80-char cap.
//

import Foundation
import XCTest
@testable import BurinCore

final class ToolSummaryTests: XCTestCase {

    // MARK: - Input: name-specific rules

    func testLookWithPath() {
        XCTAssertEqual(
            input("look", ["path": "Sources/Foo/Bar.swift"]),
            "Sources/Foo/Bar.swift"
        )
    }

    func testLookWithoutPath() {
        XCTAssertEqual(input("look", [:]), "project files")
    }

    func testSearchWithPathAndPattern() {
        let result = input("search", ["path": "Sources", "pattern": "TODO"])
        XCTAssertEqual(result, "TODO in Sources")
    }

    func testSearchWithPatternOnly() {
        let result = input("search", ["pattern": "fixme"])
        XCTAssertEqual(result, "fixme")
    }

    /// `query` is what the search tool itself sends; reading only `pattern` showed "//".
    func testSearchWithItsOwnQueryParameter() {
        XCTAssertEqual(input("search", ["query": "func Slug"]), "func Slug")
    }

    func testScanWorkspaceSummary() {
        let result = input("scan_workspace", ["path": "Sources", "pattern": "console.log($ARG)"])
        XCTAssertEqual(result, "Sources, console.log($ARG)")
    }

    func testGlobWithFolderAndPattern() {
        let result = input("glob", ["folder": "Sources", "pattern": "**/*.swift"])
        XCTAssertEqual(result, "Sources **/*.swift")
    }

    func testWebSearch() {
        XCTAssertEqual(
            input("web_search", ["query": "swift concurrency"]),
            "'swift concurrency'"
        )
    }

    func testWebFetch() {
        XCTAssertEqual(
            input("web_fetch", ["url": "https://swift.org"]),
            "https://swift.org"
        )
    }

    func testRunCommandTruncated() {
        let longCmd = String(repeating: "a", count: 80)
        let result = input("run", ["command": longCmd])
        XCTAssertEqual(result.count, 60)
    }

    /// A beta tester saw `run ?` for every `run({argv: [...]})` call.
    /// The TUI tests the same vectors, so both surfaces label a command alike.
    func testEverySharedCommandVectorHolds() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("spec/command-argument-vectors.json")
        let doc = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let vectors = try XCTUnwrap(doc["vectors"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(vectors.count, 13, "vector table shrank; that is a spec change")
        for vector in vectors {
            let raw = try XCTUnwrap(vector["input"] as? [String: Any])
            let expected = try XCTUnwrap(vector["expected"] as? String)
            XCTAssertEqual(input("run", raw), expected, "input: \(raw)")
        }
    }

    func testRunIntentOnly() {
        XCTAssertEqual(input("run", ["intent": "test"]), "test")
    }

    func testRunIntentWithFilter() {
        XCTAssertEqual(input("run", ["intent": "test", "filter": "MyTest"]), "test: MyTest")
    }

    func testLspDefinition() {
        let result = input("lsp_definition", ["path": "foo.swift", "line": 9])
        XCTAssertEqual(result, "foo.swift:10")
    }

    func testLspReferences() {
        let result = input("lsp_references", ["path": "bar.ts", "line": 0])
        XCTAssertEqual(result, "bar.ts:1")
    }

    func testLspHover() {
        let result = input("lsp_hover", ["path": "baz.rs", "line": 41])
        XCTAssertEqual(result, "baz.rs:42")
    }

    func testRuntimeIntrospectionTools() {
        XCTAssertEqual(input("current_model", [:]), "runtime model")
        XCTAssertEqual(input("current_provider", [:]), "runtime provider")
        XCTAssertEqual(input("current_context_window", [:]), "context window")
        XCTAssertEqual(input("current_harn_version", [:]), "Harn version")
        XCTAssertEqual(input("current_harness", [:]), "runtime harness")
    }

    func testApplyStructuredEdit() {
        let result = input("apply_structured_edit", ["path": "foo.swift", "target": "someFunc"])
        XCTAssertEqual(result, "foo.swift → someFunc")
    }

    func testImplementSection() {
        let result = input("implement_section", ["path": "foo.swift", "target": "body"])
        XCTAssertEqual(result, "foo.swift → \"body\"")
    }

    func testRunCodemodPreviewSummary() {
        let result = input("run_codemod", [
            "path": "Sources",
            "rule_id": "destructure-defaults",
            "dry_run": true
        ])
        XCTAssertEqual(result, "preview Sources, destructure-defaults")
    }

    func testRunCodemodApplySummary() {
        let result = input("run_codemod", [
            "paths": ["Sources", "scripts"],
            "rule_pack": "rules/std",
            "dry_run": false
        ])
        XCTAssertEqual(result, "apply Sources, rules/std")
    }

    func testRunTestWithFile() {
        XCTAssertEqual(input("run_test", ["file": "Tests/FooTests.swift"]), "Tests/FooTests.swift")
    }

    func testRunTestWithName() {
        XCTAssertEqual(input("run_test", ["name": "testFoo"]), "'testFoo'")
    }

    func testRunTestAll() {
        XCTAssertEqual(input("run_test", [:]), "all tests")
    }

    func testGitHistoryBlame() {
        let result = input("git_history", ["blame": true, "path": "Sources/Foo.swift"])
        XCTAssertEqual(result, "blame Sources/Foo.swift")
    }

    func testGitHistoryLog() {
        XCTAssertEqual(input("git_history", ["path": "Sources/Foo.swift"]), "Sources/Foo.swift")
    }

    func testGitHistoryProjectLog() {
        XCTAssertEqual(input("git_history", [:]), "project log")
    }

    func testDiscoverToolsWithCategories() {
        let result = input("discover_tools", ["categories": ["read", "edit"]])
        XCTAssertEqual(result, "read, edit")
    }

    func testDiscoverToolsNone() {
        XCTAssertEqual(input("discover_tools", [:]), "categories")
    }

    func testBundleReportsOperationCount() {
        let result = input("bundle", [
            "ops": [
                ["call_id": "one", "tool": "look", "args": ["path": "a.ts"]],
                ["call_id": "two", "tool": "search", "args": ["pattern": "TODO"]]
            ]
        ])
        XCTAssertEqual(result, "2 bundled reads")
        XCTAssertEqual(input("bundle", [:]), "bundled reads")
    }

    func testLoadSkillShowsSkillName() {
        XCTAssertEqual(input("load_skill", ["name": "typescript-scripting"]), "typescript-scripting")
    }

    func testAskUserQuestion() {
        let result = input("ask_user_question", ["question": "What should I do?"])
        XCTAssertEqual(result, "What should I do?")
    }

    func testInspectTestResultsLevel() {
        XCTAssertEqual(input("inspect_test_results", ["level": 2]), "level 2")
    }

    func testAgentProgressMessage() {
        XCTAssertEqual(
            input("agent_progress", ["message": "Investigated the codebase"]),
            "Investigated the codebase"
        )
    }

    func testAgentProgressEntries() {
        let result = input("agent_progress", [
            "entries": [
                ["content": "Read the renderer", "status": "completed"],
                ["content": "Run tests", "status": "pending"]
            ]
        ])
        XCTAssertEqual(result, "2 progress entries")
    }

    // MARK: - Input: kind-based fallback rules

    func testReadKindFallbackPath() {
        XCTAssertEqual(
            input("some_read_tool", ["path": "foo.swift"], kind: .read),
            "foo.swift"
        )
    }

    func testReadKindFallbackFile() {
        XCTAssertEqual(
            input("some_read_tool", ["file": "bar.swift"], kind: .read),
            "bar.swift"
        )
    }

    func testEditKindFallbackPath() {
        XCTAssertEqual(
            input("custom_edit", ["path": "main.swift"], kind: .edit),
            "main.swift"
        )
    }

    func testDeleteKindFallbackPath() {
        XCTAssertEqual(
            input("delete_file", ["path": "old.swift"], kind: .delete),
            "old.swift"
        )
    }

    func testMoveKindFallback() {
        let result = input("move_file", ["path": "a.swift", "destination": "b.swift"], kind: .move)
        XCTAssertEqual(result, "a.swift → b.swift")
    }

    func testSearchKindFallbackPattern() {
        XCTAssertEqual(
            input("grep", ["pattern": "struct Foo"], kind: .search),
            "'struct Foo'"
        )
    }

    func testSearchKindFallbackQuery() {
        XCTAssertEqual(
            input("agent_search", ["query": "actor model"], kind: .search),
            "'actor model'"
        )
    }

    func testExecuteKindFallbackCommand() {
        XCTAssertEqual(
            input("run_build_command", ["command": "swift build"], kind: .execute),
            "swift build"
        )
    }

    func testFetchKindFallbackUrl() {
        XCTAssertEqual(
            input("fetch", ["url": "https://example.com"], kind: .fetch),
            "https://example.com"
        )
    }

    func testThinkKindFallbackQuestion() {
        XCTAssertEqual(
            input("think", ["question": "What is the best approach?"], kind: .think),
            "What is the best approach?"
        )
    }

    func testOtherKindFallbackKeys() {
        let result = input("unknown_tool", ["zz_key": "v", "aa_key": "v"], kind: .other)
        XCTAssertEqual(result, "aa_key, zz_key")
    }

    func testOtherKindEmptyArgs() {
        XCTAssertEqual(input("unknown_tool", [:], kind: .other), "")
    }

    // MARK: - Input: name aliases resolve through ToolPresentation.canonicalName

    func testReadFileAliasResolvesToLook() {
        let result = input("read_file", ["path": "Sources/Foo.swift"])
        XCTAssertTrue(result.hasSuffix("Foo.swift"), "Got: \(result)")
    }

    // MARK: - Input: 80-char cap

    func testInputCappedAt80Chars() {
        let longPath = String(repeating: "a", count: 100) + ".swift"
        let result = input("look", ["path": longPath])
        XCTAssertLessThanOrEqual(result.count, 80)
        XCTAssertTrue(result.hasSuffix("…"))
    }

    // MARK: - Input: unknown tool fallback

    func testUnknownToolDoesNotCrash() {
        let result = input("totally_made_up_tool_xyz", ["foo": "bar"])
        XCTAssertFalse(result.isEmpty)
    }

    // MARK: - Output: execute

    func testOutputExecuteExitCode() {
        let output = ACPValue.object(["exit_code": .int(0)])
        let result = ToolSummarizer.summarizeOutput(rawOutput: output, kind: .execute)
        XCTAssertEqual(result, "exit 0")
    }

    func testOutputExecuteExitCodeWithDuration() {
        let output = ACPValue.object(["exit_code": .int(1)])
        let result = ToolSummarizer.summarizeOutput(rawOutput: output, kind: .execute, durationMs: 124)
        XCTAssertEqual(result, "exit 1, 124ms")
    }

    func testOutputExecuteExitInContent() {
        let output = ACPValue.string("Build succeeded\nexit 0\n")
        let result = ToolSummarizer.summarizeOutput(rawOutput: output, kind: .execute)
        XCTAssertEqual(result, "exit 0")
    }

    // MARK: - Output: search

    func testOutputSearchCount() {
        let output = ACPValue.object(["count": .int(12)])
        XCTAssertEqual(ToolSummarizer.summarizeOutput(rawOutput: output, kind: .search), "12 matches")
    }

    func testOutputSearchCountSingular() {
        let output = ACPValue.object(["count": .int(1)])
        XCTAssertEqual(ToolSummarizer.summarizeOutput(rawOutput: output, kind: .search), "1 match")
    }

    func testOutputSearchMatchesArray() {
        let output = ACPValue.object(["matches": .array([.string("a"), .string("b"), .string("c")])])
        XCTAssertEqual(ToolSummarizer.summarizeOutput(rawOutput: output, kind: .search), "3 matches")
    }

    func testOutputSearchMatchesCount() {
        let output = ACPValue.object(["matches_count": .int(7)])
        XCTAssertEqual(ToolSummarizer.summarizeOutput(rawOutput: output, kind: .search), "7 matches")
    }

    func testOutputScanWorkspaceSummaryCount() {
        let output = ACPValue.object(["summary": .object(["matches": .int(4)])])
        XCTAssertEqual(
            ToolSummarizer.summarizeOutput(rawOutput: output, kind: .search, name: "scan_workspace"),
            "4 matches"
        )
    }

    // MARK: - Output: read

    func testOutputReadPathAndLines() {
        let output = ACPValue.object([
            "path": .string("foo.swift"),
            "start_line": .int(12),
            "end_line": .int(34)
        ])
        XCTAssertEqual(ToolSummarizer.summarizeOutput(rawOutput: output, kind: .read), "foo.swift, lines 12–34")
    }

    func testOutputReadPathOnly() {
        let output = ACPValue.object(["path": .string("bar.swift")])
        XCTAssertEqual(ToolSummarizer.summarizeOutput(rawOutput: output, kind: .read), "bar.swift")
    }

    // MARK: - Output: edit

    func testOutputEditFilesWrittenSingular() {
        let output = ACPValue.object(["files_written": .int(1)])
        XCTAssertEqual(ToolSummarizer.summarizeOutput(rawOutput: output, kind: .edit), "wrote 1 file")
    }

    func testOutputEditChangedLinesWinsOverFullFileMarkerFields() {
        let output = ACPValue.object(["changed_lines": .int(2), "line_count": .int(3000)])
        XCTAssertEqual(ToolSummarizer.summarizeOutput(rawOutput: output, kind: .edit), "changed 2 lines")
    }

    func testOutputEditFilesWrittenPlural() {
        let output = ACPValue.object(["files_written": .int(3)])
        XCTAssertEqual(ToolSummarizer.summarizeOutput(rawOutput: output, kind: .edit), "wrote 3 files")
    }

    func testOutputRunCodemodDryRunSummary() {
        let output = ACPValue.object([
            "dry_run": .bool(true),
            "summary": .object(["changed": .int(2)])
        ])
        XCTAssertEqual(
            ToolSummarizer.summarizeOutput(rawOutput: output, kind: .edit, name: "run_codemod"),
            "would change 2 files"
        )
    }

    func testOutputRunCodemodApplySummary() {
        let output = ACPValue.object([
            "dry_run": .bool(false),
            "summary": .object(["applied": .int(1)])
        ])
        XCTAssertEqual(
            ToolSummarizer.summarizeOutput(rawOutput: output, kind: .edit, name: "run_codemod"),
            "rewrote 1 file"
        )
    }

    // MARK: - Output: nil / empty

    func testOutputNilReturnsEmpty() {
        XCTAssertEqual(ToolSummarizer.summarizeOutput(rawOutput: nil, kind: .read), "")
    }

    func testOutputEmptyObjectReturnsEmpty() {
        let output = ACPValue.object([:])
        XCTAssertEqual(ToolSummarizer.summarizeOutput(rawOutput: output, kind: .edit), "")
    }

    // MARK: - Error summary

    func testErrorSummarySchemaCategoryAndMessage() {
        let error = ToolCallError(category: .schemaValidation, message: "Missing 'path'")
        XCTAssertEqual(ToolSummarizer.summarizeError(error), "[schema] Missing 'path'")
    }

    func testErrorSummaryMCPCategory() {
        let error = ToolCallError(category: .mcpServerError, message: "connection refused")
        XCTAssertEqual(ToolSummarizer.summarizeError(error), "[MCP] connection refused")
    }

    func testErrorSummaryPermissionDenied() {
        let error = ToolCallError(category: .permissionDenied, message: "user rejected")
        XCTAssertEqual(ToolSummarizer.summarizeError(error), "[denied] user rejected")
    }

    func testErrorSummaryMessageTruncatedAt60() {
        let longMsg = String(repeating: "x", count: 80)
        let error = ToolCallError(category: .toolError, message: longMsg)
        let result = ToolSummarizer.summarizeError(error)
        XCTAssertTrue(result.hasSuffix("…"))
        XCTAssertTrue(result.hasPrefix("[tool error]"))
    }

    func testErrorCategoryDisplayLabels() {
        let expected: [(ToolCallError.Category, String)] = [
            (.schemaValidation, "schema"),
            (.toolError, "tool error"),
            (.mcpServerError, "MCP"),
            (.hostBridgeError, "bridge"),
            (.permissionDenied, "denied"),
            (.rejectedLoop, "rejected"),
            (.timeout, "timeout"),
            (.network, "network"),
            (.environment, "environment"),
            (.cancelled, "cancelled"),
            (.unknown, "error")
        ]
        for (category, label) in expected {
            XCTAssertEqual(category.displayLabel, label, "category \(category) displayLabel mismatch")
        }
    }

    // MARK: - All ACPToolKind input rules exercise (coverage guard)

    func testEveryACPToolKindInputRuleDoesNotCrash() {
        let sampleArgs: [ACPToolKind: [String: Any]] = [
            .read: ["path": "foo.swift"],
            .edit: ["path": "foo.swift"],
            .delete: ["path": "foo.swift"],
            .move: ["path": "a.swift", "destination": "b.swift"],
            .search: ["pattern": "TODO"],
            .execute: ["command": "swift build"],
            .fetch: ["url": "https://example.com"],
            .think: ["question": "What next?"],
            .other: ["key": "value"]
        ]
        for kind in ACPToolKind.allCases {
            let args = sampleArgs[kind] ?? [:]
            let result = ToolSummarizer.summarizeInput(name: "test_tool", input: args, kind: kind)
            XCTAssertFalse(result.count > 80, "kind \(kind) result exceeded 80 chars: \(result)")
        }
    }

    // MARK: - Helpers

    private func input(
        _ name: String,
        _ args: [String: Any],
        kind: ACPToolKind? = nil
    ) -> String {
        ToolSummarizer.summarizeInput(name: name, input: args, kind: kind)
    }
}
