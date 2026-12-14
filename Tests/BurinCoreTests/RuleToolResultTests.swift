//
//  RuleToolResultTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

final class RuleToolResultTests: XCTestCase {
    func testParsesScanWorkspaceTablesAndMatches() throws {
        let output = try acp([
            "ok": true,
            "status": "ok",
            "message": "2 match(es) across 1 file(s)",
            "summary": [
                "matches": 2,
                "files": 1,
                "rules": 1,
                "shown_matches": 2
            ],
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
                    "summary": ["total_rows": 2],
                    "rows": [
                        ["path": "src/app.js", "callee": "console.log"],
                        ["path": "src/app.js", "callee": "console.warn"]
                    ]
                ]
            ],
            "safety_buckets": ["behavior-preserving": 1],
            "errors": []
        ])

        guard case .scan(let result) = RuleToolResult.parse(toolName: "scan_workspace", output: output) else {
            return XCTFail("Expected scan result")
        }

        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.summary.first?.key, "matches")
        XCTAssertEqual(result.matches.first?.captures, [RuleDisplayField(key: "ARG", value: "1")])
        XCTAssertEqual(result.dataTables.first?.columns, ["callee", "path"])
        XCTAssertEqual(result.dataTables.first?.rows.count, 2)
        XCTAssertEqual(result.safetyBuckets, [RuleSafetyBucket(safety: "behavior-preserving", count: 1)])
    }

    func testParsesCodemodPreviewAndBuildsApplyArguments() throws {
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
                    "safety": "behaviorPreserving",
                    "changed": true,
                    "applied": false,
                    "idempotent": false,
                    "diff": "--- a/src/app.js\n+++ b/src/app.js\n-console.log(1)\n+debug(1)\n"
                ]
            ],
            "safety_buckets": ["behaviorPreserving": 1],
            "blocked_safety": [],
            "errors": []
        ])
        let input = try acp([
            "pattern": "console.log($ARG)",
            "fix": "debug($ARG)",
            "path": "src"
        ])

        guard case .codemod(let result) = RuleToolResult.parse(toolName: "run_codemod", output: output) else {
            return XCTFail("Expected codemod result")
        }

        XCTAssertTrue(result.canRequestApply)
        XCTAssertEqual(result.diffs.first?.safety, "behavior-preserving")
        let arguments = try XCTUnwrap(result.applyArguments(from: input)?.objectValue)
        XCTAssertEqual(arguments["dry_run"]?.boolValue, false)
        XCTAssertEqual(arguments["preview_id"]?.stringValue, "abc123")
        XCTAssertEqual(arguments["pattern"]?.stringValue, "console.log($ARG)")
        XCTAssertTrue(try XCTUnwrap(result.applyArgumentsJSONString(from: input)).contains("\"preview_id\""))
    }

    func testUnsafeCodemodPreviewCannotRequestApplyWithoutBlockedSafetyField() throws {
        let output = try acp([
            "ok": true,
            "status": "dry_run",
            "dry_run": true,
            "message": "1 file(s) would change.",
            "preview_id": "abc123",
            "diffs": [
                [
                    "path": "src/app.js",
                    "rule_id": "rename",
                    "safety": "scope-local",
                    "changed": true,
                    "diff": "-a\n+b\n"
                ]
            ]
        ])

        guard case .codemod(let result) = RuleToolResult.parse(toolName: "run_codemod", output: output) else {
            return XCTFail("Expected codemod result")
        }

        XCTAssertFalse(result.canRequestApply)
        XCTAssertNil(result.applyArguments(from: .object([:])))
    }

    func testBlockedCodemodCannotRequestApply() throws {
        let output = try acp([
            "ok": false,
            "status": "blocked",
            "dry_run": false,
            "message": "Apply blocked.",
            "expected_preview_id": "current",
            "supplied_preview_id": "stale",
            "diffs": [],
            "safety_buckets": ["scope-local": 1]
        ])

        guard case .codemod(let result) = RuleToolResult.parse(toolName: "run_codemod", output: output) else {
            return XCTFail("Expected codemod result")
        }

        XCTAssertFalse(result.canRequestApply)
        XCTAssertNil(result.applyArguments(from: .object([:])))
        XCTAssertEqual(result.expectedPreviewID, "current")
        XCTAssertEqual(result.suppliedPreviewID, "stale")
    }

    private func acp(_ object: [String: Any]) throws -> ACPValue {
        try XCTUnwrap(ACPValue(jsonObject: object))
    }
}
