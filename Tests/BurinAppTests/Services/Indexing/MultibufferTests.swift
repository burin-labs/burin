//
//  MultibufferTests.swift
//  burin
//
//  Tests for MultibufferService (range merging, excerpt creation)
//  and MultibufferDocument (excerpt tracking, save-back).
//

import XCTest
@testable import BurinApp

final class MultibufferServiceTests: XCTestCase {

    // MARK: - Range Merging

    @MainActor
    func testMergeRangesSingle() {
        let ranges = MultibufferService.shared.mergeRanges([10], totalLines: 100, context: 3)
        XCTAssertEqual(ranges, [7...13])
    }

    @MainActor
    func testMergeRangesOverlapping() {
        let ranges = MultibufferService.shared.mergeRanges([10, 12], totalLines: 100, context: 3)
        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(ranges[0], 7...15)
    }

    @MainActor
    func testMergeRangesAdjacent() {
        // (7-13) and (14-20) are adjacent → merge
        let ranges = MultibufferService.shared.mergeRanges([10, 17], totalLines: 100, context: 3)
        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(ranges[0], 7...20)
    }

    @MainActor
    func testMergeRangesNonOverlapping() {
        let ranges = MultibufferService.shared.mergeRanges([10, 30], totalLines: 100, context: 3)
        XCTAssertEqual(ranges.count, 2)
        XCTAssertEqual(ranges[0], 7...13)
        XCTAssertEqual(ranges[1], 27...33)
    }

    @MainActor
    func testMergeRangesClampsToFileBounds() {
        // Line 1 with context 3 → max(1, -2)=1
        let ranges = MultibufferService.shared.mergeRanges([1], totalLines: 5, context: 3)
        XCTAssertEqual(ranges[0].lowerBound, 1)
        XCTAssertEqual(ranges[0].upperBound, 4)

        // Line 5 with context 3 in 5-line file → clamped upper bound
        let ranges2 = MultibufferService.shared.mergeRanges([5], totalLines: 5, context: 3)
        XCTAssertEqual(ranges2[0].upperBound, 5)
    }

    @MainActor
    func testMergeRangesEmpty() {
        let ranges = MultibufferService.shared.mergeRanges([], totalLines: 100, context: 3)
        XCTAssertTrue(ranges.isEmpty)
    }

    @MainActor
    func testMergeRangesThreeClusters() {
        let ranges = MultibufferService.shared.mergeRanges([5, 10, 12, 50, 90, 92], totalLines: 100, context: 3)
        XCTAssertEqual(ranges.count, 3)
    }

    // MARK: - Search Result → Multibuffer

    @MainActor
    func testCreateFromEmptyResults() {
        XCTAssertNil(MultibufferService.shared.createFromSearchResults([], query: "x"))
    }

    @MainActor
    func testCreateFromSearchResultsWithFile() throws {
        let tempDir = NSTemporaryDirectory() + "mb-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tempDir) }

        let filePath = (tempDir as NSString).appendingPathComponent("test.swift")
        let lines = (1...20).map { "line \($0)" }
        try lines.joined(separator: "\n").write(toFile: filePath, atomically: true, encoding: .utf8)

        let results = [
            SearchResult(filePath: filePath, relativePath: "test.swift", lineNumber: 5, lineContent: "line 5", matchRange: nil),
            SearchResult(filePath: filePath, relativePath: "test.swift", lineNumber: 15, lineContent: "line 15", matchRange: nil)
        ]

        let doc = MultibufferService.shared.createFromSearchResults(results, query: "line")
        XCTAssertNotNil(doc)
        XCTAssertEqual(doc?.title, "Search: line")
        XCTAssertEqual(doc?.excerpts.count, 2)
    }

    @MainActor
    func testCreateSkipsUnreadableFiles() {
        let results = [
            SearchResult(filePath: "/no/such/file.txt", relativePath: "file.txt", lineNumber: 1, lineContent: "x", matchRange: nil)
        ]
        XCTAssertNil(MultibufferService.shared.createFromSearchResults(results, query: "x"))
    }
}

// MARK: - MultibufferDocument Tests

final class MultibufferDocumentTests: XCTestCase {

    private func makeExcerpt(path: String = "/tmp/test.txt", range: ClosedRange<Int> = 1...5, content: String = "hello") -> MultibufferExcerpt {
        MultibufferExcerpt(
            sourceFilePath: path,
            sourceLineRange: range,
            content: content,
            originalContent: content,
            contextLines: 3
        )
    }

    @MainActor
    func testDirtyTracking() {
        let doc = MultibufferDocument(title: "Test", excerpts: [
            makeExcerpt(content: "original")
        ])
        XCTAssertFalse(doc.hasDirtyExcerpts)

        doc.updateExcerpt(id: doc.excerpts[0].id, newContent: "changed")
        XCTAssertTrue(doc.hasDirtyExcerpts)
        XCTAssertEqual(doc.dirtyFileCount, 1)
    }

    @MainActor
    func testUpdateNonexistentExcerpt() {
        let doc = MultibufferDocument(title: "Test", excerpts: [
            makeExcerpt(content: "original")
        ])
        doc.updateExcerpt(id: UUID(), newContent: "nope")
        XCTAssertEqual(doc.excerpts[0].content, "original")
    }

    @MainActor
    func testFileGroups() {
        let doc = MultibufferDocument(title: "Test", excerpts: [
            makeExcerpt(path: "/a.txt", range: 1...3),
            makeExcerpt(path: "/b.txt", range: 1...3),
            makeExcerpt(path: "/a.txt", range: 10...12)
        ])
        let groups = doc.fileGroups
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].filePath, "/a.txt")
        XCTAssertEqual(groups[0].excerpts.count, 2)
        XCTAssertEqual(groups[1].filePath, "/b.txt")
        XCTAssertEqual(groups[1].excerpts.count, 1)
    }

    @MainActor
    func testSaveAllWritesBack() async throws {
        let tempDir = NSTemporaryDirectory() + "mb-save-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tempDir) }

        let filePath = (tempDir as NSString).appendingPathComponent("test.txt")
        try "line 1\nline 2\nline 3\nline 4\nline 5".write(toFile: filePath, atomically: true, encoding: .utf8)

        let doc = MultibufferDocument(title: "Test", excerpts: [
            MultibufferExcerpt(
                sourceFilePath: filePath,
                sourceLineRange: 2...4,
                content: "line 2\nline 3\nline 4",
                originalContent: "line 2\nline 3\nline 4",
                contextLines: 0
            )
        ])

        // Edit the excerpt
        doc.updateExcerpt(id: doc.excerpts[0].id, newContent: "CHANGED 2\nCHANGED 3\nCHANGED 4")

        let saved = await doc.saveAll()
        XCTAssertTrue(saved.errors.isEmpty)
        XCTAssertEqual(saved.savedPaths, [filePath])
        XCTAssertFalse(doc.hasDirtyExcerpts)

        // Verify file was patched correctly
        let result = try String(contentsOfFile: filePath, encoding: .utf8)
        XCTAssertEqual(result, "line 1\nCHANGED 2\nCHANGED 3\nCHANGED 4\nline 5")
    }

    @MainActor
    func testSaveAllReportsErrors() async {
        let doc = MultibufferDocument(title: "Test", excerpts: [
            MultibufferExcerpt(
                sourceFilePath: "/nonexistent/path/file.txt",
                sourceLineRange: 1...1,
                content: "changed",
                originalContent: "original",
                contextLines: 0
            )
        ])
        let saved = await doc.saveAll()
        XCTAssertEqual(saved.errors.count, 1)
        XCTAssertTrue(saved.savedPaths.isEmpty)
    }

    @MainActor
    func testSaveRefusesStaleMissingAndOverlappingLinesBeforeWritingAnyFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("a.txt")
        let second = root.appendingPathComponent("b.txt")
        let content = "one\ntwo\nthree"
        try content.write(to: first, atomically: true, encoding: .utf8)
        try content.write(to: second, atomically: true, encoding: .utf8)
        func edit(_ path: String, _ range: ClosedRange<Int>, _ original: String) -> MultibufferExcerpt {
            MultibufferExcerpt(sourceFilePath: path, sourceLineRange: range, content: "changed",
                               originalContent: original, contextLines: 0)
        }
        let invalid = [
            [edit(second.path, 2...2, "old text")],
            [edit(second.path, 7...7, "missing")],
            [edit(second.path, 1...2, "one\ntwo"), edit(second.path, 2...3, "two\nthree")]
        ]
        for excerpts in invalid {
            let doc = MultibufferDocument(title: "Test", excerpts: [edit(first.path, 1...1, "one")] + excerpts)
            let saved = await doc.saveAll()
            XCTAssertTrue(saved.savedPaths.isEmpty)
            XCTAssertEqual(saved.errors.count, 1)
            XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), content)
            XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), content)
        }
    }

    @MainActor
    func testSavingAnExpandedExcerptKeepsLaterEditsAligned() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("prompt.txt")
        try "one\ntwo\nthree".write(to: file, atomically: true, encoding: .utf8)
        let doc = MultibufferDocument(title: "Test", excerpts: [
            makeExcerpt(path: file.path, range: 1...1, content: "one"),
            makeExcerpt(path: file.path, range: 3...3, content: "three")
        ])
        doc.updateExcerpt(id: doc.excerpts[0].id, newContent: "first\nextra")
        let first = await doc.saveAll()
        XCTAssertTrue(first.errors.isEmpty)
        XCTAssertEqual(doc.excerpts[0].sourceLineRange, 1...2)
        XCTAssertEqual(doc.excerpts[1].sourceLineRange, 4...4)
        doc.updateExcerpt(id: doc.excerpts[1].id, newContent: "last")
        let second = await doc.saveAll()
        XCTAssertTrue(second.errors.isEmpty)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "first\nextra\ntwo\nlast")
    }
}
