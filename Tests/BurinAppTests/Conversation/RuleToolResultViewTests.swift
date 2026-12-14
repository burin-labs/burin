//
//  RuleToolResultViewTests.swift
//  BurinAppTests
//

import BurinCore
import SwiftUI
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class RuleToolResultViewTests: XCTestCase {
    func testScanResultRendersFindingsDataTableAndSafety() throws {
        let output = try acp([
            "ok": true,
            "status": "ok",
            "message": "1 match(es) across 1 file(s)",
            "summary": ["matches": 1, "files": 1, "rules": 1],
            "matches": [
                [
                    "path": "src/app.js",
                    "location": "1:1",
                    "text": "console.log(1)",
                    "rule_id": "no-console",
                    "captures": ["ARG": "1"]
                ]
            ],
            "data_tables": [
                [
                    "rule_id": "no-console",
                    "summary": ["total_rows": 1],
                    "rows": [["path": "src/app.js", "callee": "console.log"]]
                ]
            ],
            "safety_buckets": ["behavior-preserving": 1]
        ])
        let result = try XCTUnwrap(RuleToolResult.parse(toolName: "scan_workspace", output: output))
        let view = AgentRuleToolResultView(entry: entry(name: "scan_workspace"), result: result, onApplyCodemodPreview: nil)

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("Findings"), "Expected findings section; got \(texts)")
        XCTAssertTrue(texts.contains("Data table"), "Expected data table section; got \(texts)")
        XCTAssertTrue(texts.contains("behavior-preserving"), "Expected safety chip; got \(texts)")
        XCTAssertTrue(texts.contains("console.log(1)"), "Expected match text; got \(texts)")
    }

    func testCodemodResultRendersDiffAndApplyAction() throws {
        let input = try acp([
            "pattern": "console.log($ARG)",
            "fix": "debug($ARG)",
            "path": "src"
        ])
        let output = try acp([
            "ok": true,
            "status": "dry_run",
            "dry_run": true,
            "message": "1 file(s) would change.",
            "summary": ["changed": 1, "applied": 0, "files": 1, "rules": 1],
            "preview_id": "abc123",
            "diffs": [
                [
                    "path": "src/app.js",
                    "rule_id": "rename",
                    "safety": "behavior-preserving",
                    "changed": true,
                    "applied": false,
                    "idempotent": false,
                    "diff": "--- a/src/app.js\n+++ b/src/app.js\n-console.log(1)\n+debug(1)\n"
                ]
            ],
            "safety_buckets": ["behavior-preserving": 1],
            "blocked_safety": []
        ])
        let result = try XCTUnwrap(RuleToolResult.parse(toolName: "run_codemod", output: output))
        var appliedPreviewID: String?
        let view = AgentRuleToolResultView(
            entry: entry(name: "run_codemod", kind: .edit, rawInput: input, rawOutput: output),
            result: result,
            onApplyCodemodPreview: { _, codemod in
                appliedPreviewID = codemod.previewID
            }
        )

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("Diffs"), "Expected diffs section; got \(texts)")
        XCTAssertTrue(texts.contains("src/app.js"), "Expected file diff header; got \(texts)")
        XCTAssertTrue(texts.contains("-console.log(1)"), "Expected removed diff line; got \(texts)")
        XCTAssertTrue(texts.contains("+debug(1)"), "Expected added diff line; got \(texts)")
        XCTAssertTrue(texts.contains("Apply safe changes"), "Expected apply action; got \(texts)")

        let applyButton = try XCTUnwrap(
            try view.inspect().findAll(ViewType.Button.self).first {
                (try? $0.accessibilityLabel().string()) == "Apply safe codemod changes"
            }
        )
        try applyButton.tap()
        XCTAssertEqual(appliedPreviewID, "abc123")
    }

    func testBlockedCodemodRendersGateStateWithoutApplyAction() throws {
        let output = try acp([
            "ok": false,
            "status": "blocked",
            "dry_run": false,
            "message": "Apply blocked.",
            "expected_preview_id": "current",
            "supplied_preview_id": "stale",
            "diffs": [
                [
                    "path": "src/app.js",
                    "rule_id": "rename",
                    "safety": "scope-local",
                    "changed": true,
                    "applied": false,
                    "diff": "-a\n+b\n"
                ]
            ],
            "safety_buckets": ["scope-local": 1],
            "blocked_safety": [
                [
                    "path": "src/app.js",
                    "rule_id": "rename",
                    "safety": "scope-local",
                    "changed": true,
                    "applied": false,
                    "diff": "-a\n+b\n"
                ]
            ]
        ])
        let result = try XCTUnwrap(RuleToolResult.parse(toolName: "run_codemod", output: output))
        let view = AgentRuleToolResultView(
            entry: entry(name: "run_codemod", kind: .edit, rawOutput: output),
            result: result,
            onApplyCodemodPreview: { _, _ in XCTFail("blocked codemods should not expose apply") }
        )

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("Blocked safety"), "Expected blocked safety section; got \(texts)")
        XCTAssertTrue(texts.contains("scope-local"), "Expected unsafe safety chip; got \(texts)")
        XCTAssertFalse(texts.contains("Apply safe changes"), "Blocked result must not expose apply")
    }

    func testApplyPromptRoutesThroughRunCodemodGate() throws {
        let input = try acp([
            "pattern": "console.log($ARG)",
            "fix": "debug($ARG)",
            "path": "src",
            "dry_run": true
        ])
        let output = try acp([
            "ok": true,
            "status": "dry_run",
            "dry_run": true,
            "preview_id": "abc123",
            "diffs": [
                [
                    "path": "src/app.js",
                    "rule_id": "rename",
                    "safety": "format-only",
                    "changed": true,
                    "diff": "-a\n+b\n"
                ]
            ]
        ])
        guard case .codemod(let result) = RuleToolResult.parse(toolName: "run_codemod", output: output) else {
            return XCTFail("Expected codemod result")
        }

        let prompt = try XCTUnwrap(ruleCodemodApplyPrompt(
            entry: entry(name: "run_codemod", kind: .edit, rawInput: input, rawOutput: output),
            result: result
        ))
        XCTAssertTrue(prompt.contains("through the rule-engine gate"))
        XCTAssertTrue(prompt.contains("run_codemod("))
        XCTAssertTrue(prompt.contains("\"dry_run\" : false"))
        XCTAssertTrue(prompt.contains("\"preview_id\" : \"abc123\""))
    }

    private func entry(
        name: String,
        kind: ACPToolKind = .search,
        rawInput: ACPValue? = nil,
        rawOutput: ACPValue? = nil
    ) -> ToolCallEntry {
        ToolCallEntry(
            id: "tool-1",
            name: name,
            kind: kind,
            lifecycle: .completed,
            rawInput: rawInput,
            rawOutput: rawOutput,
            startedAt: Date(timeIntervalSince1970: 0)
        )
    }

    private func acp(_ object: [String: Any]) throws -> ACPValue {
        try XCTUnwrap(ACPValue(jsonObject: object))
    }
}
