//
//  CodemodBatchPreviewTests.swift
//  BurinAppTests
//

import Foundation
import BurinCore
import LSPClient
import XCTest
@testable import BurinApp

@MainActor
final class CodemodBatchPreviewTests: XCTestCase {
    func testParseRunCodemodPreviewFromStructuredOutput() throws {
        let output = try XCTUnwrap(ACPValue(jsonObject: [
            "status": "dry_run",
            "dry_run": true,
            "message": "2 file(s) would change",
            "preview_id": "abc123",
            "safety_buckets": [
                "behavior-preserving": 1,
                "scope-local": 1
            ],
            "diffs": [
                [
                    "path": "Sources/App.swift",
                    "rule_id": "no-debug",
                    "safety": "behavior-preserving",
                    "diff": """
                    --- Sources/App.swift
                    +++ Sources/App.swift
                    @@ -1 +1 @@
                    -debug(1)
                    +log(1)
                    """,
                    "changed": true
                ],
                [
                    "path": "Sources/Other.swift",
                    "rule_id": "widen-scope",
                    "safety": "scope-local",
                    "diff": """
                    --- Sources/Other.swift
                    +++ Sources/Other.swift
                    @@ -1 +1 @@
                    -foo()
                    +bar()
                    """,
                    "changed": true
                ]
            ],
            "errors": [
                ["rule_id": "broken", "error": "parse failed"]
            ]
        ]))

        let preview = try XCTUnwrap(CodemodBatchPreview.parse(toolName: "run_codemod", rawOutput: output))
        for name in ["Tool.run_codemod", "RUN_CODEMOD", " run_codemod ", "custom_codemod"] {
            XCTAssertNil(CodemodBatchPreview.parse(toolName: name, rawOutput: output))
        }

        XCTAssertEqual(preview.previewID, "abc123")
        XCTAssertEqual(preview.status, "dry_run")
        XCTAssertEqual(preview.changes.count, 2)
        XCTAssertEqual(preview.safeChanges.map(\.path), ["Sources/App.swift"])
        XCTAssertEqual(preview.reviewableChanges.count, 2)
        XCTAssertEqual(preview.safetyBuckets[.behaviorPreserving], 1)
        XCTAssertEqual(preview.safetyBuckets[.scopeLocal], 1)
        XCTAssertEqual(preview.errors.first?.message, "parse failed")
    }

    func testParseRunCodemodPreviewFromJSONStringOutput() throws {
        let json = """
        {
          "status": "dry_run",
          "dry_run": true,
          "preview_id": "json-preview",
          "diffs": [{
            "path": "a.swift",
            "rule_id": "r",
            "safety": "format-only",
            "diff": "--- a.swift\\n+++ a.swift\\n@@ -1 +1 @@\\n-a\\n+b"
          }],
          "safety_buckets": {"format-only": 1}
        }
        """

        let preview = try XCTUnwrap(CodemodBatchPreview.parse(toolName: "run_codemod", rawOutput: .string(json)))

        XCTAssertEqual(preview.previewID, "json-preview")
        XCTAssertEqual(preview.changes.first?.safety, .formatOnly)
    }

    func testChangeIDsIncludeDiffFingerprint() throws {
        let first = try makeChange(path: "App.swift", safety: .behaviorPreserving, diff: """
        --- App.swift
        +++ App.swift
        @@ -1 +1 @@
        -a
        +b
        """)
        let second = try makeChange(path: "App.swift", safety: .behaviorPreserving, diff: """
        --- App.swift
        +++ App.swift
        @@ -1 +1 @@
        -a
        +c
        """)

        XCTAssertNotEqual(first.id, second.id)
    }

    func testApplySafePatchUnderProjectRoot() throws {
        let root = try makeTempProject()
        let path = root.appendingPathComponent("Sources/App.swift")
        try FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "debug(1)\n".write(to: path, atomically: true, encoding: .utf8)
        let change = try makeChange(path: "Sources/App.swift", safety: .behaviorPreserving, diff: """
        --- Sources/App.swift
        +++ Sources/App.swift
        @@ -1 +1 @@
        -debug(1)
        +log(1)
        """)

        let result = CodemodBatchApplier.apply(changes: [change], projectRoot: root.path)

        XCTAssertEqual(result.appliedCount, 1)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), "log(1)\n")
    }

    func testApplyRejectsStalePatch() throws {
        let root = try makeTempProject()
        let path = root.appendingPathComponent("App.swift")
        try "current()\n".write(to: path, atomically: true, encoding: .utf8)
        let change = try makeChange(path: "App.swift", safety: .behaviorPreserving, diff: """
        --- App.swift
        +++ App.swift
        @@ -1 +1 @@
        -old()
        +new()
        """)

        let result = CodemodBatchApplier.apply(changes: [change], projectRoot: root.path)

        XCTAssertEqual(result.appliedCount, 0)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), "current()\n")
    }

    func testApplyRejectsPathsOutsideProjectRoot() throws {
        let root = try makeTempProject()
        let outside = root.deletingLastPathComponent().appendingPathComponent("outside.swift")
        try "a\n".write(to: outside, atomically: true, encoding: .utf8)
        let change = try makeChange(path: "../outside.swift", safety: .behaviorPreserving, diff: """
        --- ../outside.swift
        +++ ../outside.swift
        @@ -1 +1 @@
        -a
        +b
        """)

        let result = CodemodBatchApplier.apply(changes: [change], projectRoot: root.path)

        XCTAssertEqual(result.appliedCount, 0)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "a\n")
    }

    func testApplyRequiresProjectRootForAbsolutePaths() throws {
        let root = try makeTempProject()
        let path = root.appendingPathComponent("App.swift")
        try "a\n".write(to: path, atomically: true, encoding: .utf8)
        let change = try makeChange(path: path.path, safety: .behaviorPreserving, diff: """
        --- App.swift
        +++ App.swift
        @@ -1 +1 @@
        -a
        +b
        """)

        let result = CodemodBatchApplier.apply(changes: [change], projectRoot: "")

        XCTAssertEqual(result.appliedCount, 0)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), "a\n")
    }

    private func makeTempProject() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-codemod-preview-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func makeChange(
        path: String,
        safety: HarnDiagnosticSafety,
        diff: String
    ) throws -> CodemodPreviewChange {
        try XCTUnwrap(CodemodPreviewChange(raw: [
            "path": path,
            "rule_id": "test-rule",
            "safety": safety.rawValue,
            "diff": diff,
            "changed": true
        ]))
    }
}
