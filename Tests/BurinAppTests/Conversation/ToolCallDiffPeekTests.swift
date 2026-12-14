//
//  ToolCallDiffPeekTests.swift
//  BurinAppTests
//
//  Extraction tests for the transcript inline diff-peek (TUI #2699 parity):
//  pulling (path, old, new) out of an edit tool call's args across the edit/
//  write dialects, and the inline-vs-pager budget decision.
//

import BurinCore
import XCTest
@testable import BurinApp

@MainActor
final class ToolCallDiffPeekTests: XCTestCase {

    private func entry(name: String, kind: ACPToolKind, input: ACPValue) -> ToolCallEntry {
        ToolCallEntry(id: "x", name: name, kind: kind, lifecycle: .completed, rawInput: input)
    }

    func testSearchReplaceEditExtractsOldAndNew() throws {
        let input = ACPValue.object([
            "path": .string("a/b.swift"),
            "old": .string("foo"),
            "new": .string("bar")
        ])
        let peek = try XCTUnwrap(ToolCallDiffPeek.from(entry: entry(name: "edit", kind: .edit, input: input)))
        XCTAssertEqual(peek.filePath, "a/b.swift")
        XCTAssertEqual(peek.oldText, "foo")
        XCTAssertEqual(peek.newText, "bar")
        XCTAssertTrue(peek.hasChange)
    }

    func testOldStringNewStringDialect() throws {
        let input = ACPValue.object([
            "file_path": .string("x.py"),
            "old_string": .string("a = 1"),
            "new_string": .string("a = 2")
        ])
        let peek = try XCTUnwrap(ToolCallDiffPeek.from(entry: entry(name: "edit", kind: .edit, input: input)))
        XCTAssertEqual(peek.filePath, "x.py")
        XCTAssertEqual(peek.oldText, "a = 1")
        XCTAssertEqual(peek.newText, "a = 2")
    }

    func testWholeFileWriteUsesContentAsNewSide() throws {
        let input = ACPValue.object([
            "path": .string("new.ts"),
            "content": .string("export const x = 1\n")
        ])
        let peek = try XCTUnwrap(ToolCallDiffPeek.from(entry: entry(name: "write", kind: .edit, input: input)))
        XCTAssertEqual(peek.oldText, "")
        XCTAssertEqual(peek.newText, "export const x = 1\n")
        XCTAssertTrue(peek.hasChange)
    }

    func testNoPathYieldsNoPeek() {
        let input = ACPValue.object(["old": .string("a"), "new": .string("b")])
        XCTAssertNil(ToolCallDiffPeek.from(entry: entry(name: "edit", kind: .edit, input: input)))
    }

    func testNonEditCallWithNoExtractableTextYieldsNoPeek() {
        let input = ACPValue.object(["pattern": .string("foo")])
        XCTAssertNil(ToolCallDiffPeek.from(entry: entry(name: "search", kind: .search, input: input)))
    }

    func testNilRawInputYieldsNoPeek() {
        let bare = ToolCallEntry(id: "x", name: "edit", kind: .edit, lifecycle: .completed)
        XCTAssertNil(ToolCallDiffPeek.from(entry: bare))
    }

    func testDiffLineCountReflectsChanges() {
        let peek = ToolCallDiffPeek(
            filePath: "f.swift",
            oldText: "line1\nline2\nline3",
            newText: "line1\nCHANGED\nline3"
        )
        XCTAssertGreaterThan(peek.diffLineCount, 0)
        XCTAssertTrue(peek.hasChange)
    }

    func testNoChangeWhenOldEqualsNew() {
        let peek = ToolCallDiffPeek(filePath: "f.swift", oldText: "same", newText: "same")
        XCTAssertFalse(peek.hasChange)
    }
}
