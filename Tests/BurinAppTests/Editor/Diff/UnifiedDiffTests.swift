import XCTest
@testable import BurinApp

final class UnifiedDiffTests: XCTestCase {

    // MARK: - DiffStats Summary

    func testSummaryAdditionsOnly() {
        let s = DiffStats.summary(oldText: "line1\nline2", newText: "line1\nline2\nline3\nline4")
        XCTAssertEqual(s.additions, 2)
        XCTAssertEqual(s.deletions, 0)
        XCTAssertEqual(s.hunkCount, 1)
    }

    func testSummaryDeletionsOnly() {
        let s = DiffStats.summary(oldText: "line1\nline2\nline3", newText: "line1")
        XCTAssertEqual(s.additions, 0)
        XCTAssertEqual(s.deletions, 2)
        XCTAssertEqual(s.hunkCount, 1)
    }

    func testSummaryMixedChanges() {
        let s = DiffStats.summary(oldText: "aaa\nbbb\nccc", newText: "aaa\nBBB\nccc")
        XCTAssertEqual(s.additions, 1)
        XCTAssertEqual(s.deletions, 1)
        XCTAssertEqual(s.hunkCount, 1)
    }

    func testSummaryNoChanges() {
        let s = DiffStats.summary(oldText: "same\ntext", newText: "same\ntext")
        XCTAssertEqual(s.additions, 0)
        XCTAssertEqual(s.deletions, 0)
        XCTAssertEqual(s.hunkCount, 0)
    }

    func testSummaryEmptyToContent() {
        let s = DiffStats.summary(oldText: "", newText: "line1\nline2\nline3")
        XCTAssertEqual(s.additions, 3)
        XCTAssertEqual(s.deletions, 0)
    }

    func testSummaryContentToEmpty() {
        let s = DiffStats.summary(oldText: "line1\nline2", newText: "")
        XCTAssertEqual(s.additions, 0)
        XCTAssertEqual(s.deletions, 2)
    }

    func testSummaryBothEmpty() {
        let s = DiffStats.summary(oldText: "", newText: "")
        XCTAssertEqual(s.additions, 0)
        XCTAssertEqual(s.deletions, 0)
        XCTAssertEqual(s.hunkCount, 0)
    }

    // MARK: - Aggregate Summary

    func testAggregateSummaryMultipleFiles() {
        let changes = [
            FileChange(filePath: "/a.swift", oldContent: "old1\nold2", newContent: "new1\nnew2"),
            FileChange(filePath: "/b.swift", oldContent: "keep\nremove", newContent: "keep"),
            FileChange(filePath: "/c.swift", oldContent: "x", newContent: "x\ny\nz")
        ]
        let agg = DiffStats.aggregateSummary(changes: changes)
        // a.swift: 2 add + 2 del, b.swift: 0 add + 1 del, c.swift: 2 add + 0 del
        XCTAssertEqual(agg.totalAdditions, 4)
        XCTAssertEqual(agg.totalDeletions, 3)
        XCTAssertTrue(agg.totalHunks >= 3, "Should have at least 3 hunks (one per file)")
    }

    func testReviewSummaryCombinesStatusAndDiffCounts() {
        var changes = [
            FileChange(filePath: "/a.swift", oldContent: "a\nb", newContent: "a\nB"),
            FileChange(filePath: "/b.swift", oldContent: "x\ny", newContent: "x"),
            FileChange(filePath: "/c.swift", oldContent: "m", newContent: "m\nn")
        ]
        changes[0].status = .accepted
        changes[1].status = .rejected

        let summary = DiffStats.reviewSummary(changes: changes)

        XCTAssertEqual(summary.fileCount, 3)
        XCTAssertEqual(summary.acceptedCount, 1)
        XCTAssertEqual(summary.rejectedCount, 1)
        XCTAssertEqual(summary.pendingCount, 1)
        XCTAssertTrue(summary.hasAnyPending)
        XCTAssertEqual(summary.totalAdditions, 2)
        XCTAssertEqual(summary.totalDeletions, 2)
        XCTAssertEqual(summary.totalHunks, 3)
    }

    func testReviewSummaryWithoutPendingMarksResolvedState() {
        var changes = [
            FileChange(filePath: "/a.swift", oldContent: "a", newContent: "b"),
            FileChange(filePath: "/b.swift", oldContent: "x", newContent: "x\ny")
        ]
        changes[0].status = .accepted
        changes[1].status = .rejected

        let summary = DiffStats.reviewSummary(changes: changes)

        XCTAssertFalse(summary.hasAnyPending)
        XCTAssertEqual(summary.pendingCount, 0)
        XCTAssertEqual(summary.acceptedCount, 1)
        XCTAssertEqual(summary.rejectedCount, 1)
    }

    // MARK: - Hunk Grouping with Context Lines

    func testHunkGroupingSeparateHunks() {
        // Create two changes far apart — should produce 2 separate hunks
        var oldLines: [String] = []
        var newLines: [String] = []
        for i in 0..<30 {
            oldLines.append("line \(i)")
            if i == 5 {
                newLines.append("CHANGED 5")
            } else if i == 25 {
                newLines.append("CHANGED 25")
            } else {
                newLines.append("line \(i)")
            }
        }
        let old = oldLines.joined(separator: "\n")
        let new = newLines.joined(separator: "\n")

        let hunks = DiffEngine.diff(oldText: old, newText: new, contextLines: 3)
        XCTAssertEqual(hunks.count, 2, "Two distant changes with contextLines=3 should produce 2 hunks")
    }

    func testHunkGroupingMergedHunks() {
        // Two changes close together — should merge into 1 hunk
        let old = "a\nb\nc\nd\ne\nf\ng"
        let new = "a\nB\nc\nD\ne\nf\ng"

        let hunks = DiffEngine.diff(oldText: old, newText: new, contextLines: 2)
        XCTAssertEqual(hunks.count, 1, "Two close changes should merge into 1 hunk")
    }

    func testContextLinesIncluded() {
        let old = "a\nb\nc\nd\ne\nf\ng\nh\ni\nj"
        let new = "a\nb\nc\nd\nE\nf\ng\nh\ni\nj"

        let hunks = DiffEngine.diff(oldText: old, newText: new, contextLines: 3)
        XCTAssertEqual(hunks.count, 1)

        let contextLines = hunks[0].lines.filter { $0.type == .context }
        // 3 before (b, c, d) and 3 after (f, g, h), total 6 context lines
        XCTAssertTrue(contextLines.count <= 6, "Should have at most 6 context lines (3 before + 3 after)")
        XCTAssertTrue(contextLines.count >= 3, "Should have at least 3 context lines")
    }

    // MARK: - Line Count Summary per File

    func testLineCountSummaryPerFile() {
        let change1 = FileChange(filePath: "/src/a.swift", oldContent: "a\nb\nc", newContent: "a\nB\nC\nc")
        let change2 = FileChange(filePath: "/src/b.swift", oldContent: "x\ny\nz", newContent: "x")

        let s1 = DiffStats.summary(oldText: change1.oldContent, newText: change1.newContent, filePath: change1.filePath)
        XCTAssertEqual(s1.additions, 2, "File a.swift should have 2 additions")
        XCTAssertEqual(s1.deletions, 1, "File a.swift should have 1 deletion")

        let s2 = DiffStats.summary(oldText: change2.oldContent, newText: change2.newContent, filePath: change2.filePath)
        XCTAssertEqual(s2.additions, 0, "File b.swift should have 0 additions")
        XCTAssertEqual(s2.deletions, 2, "File b.swift should have 2 deletions")
    }

    // MARK: - FileChange Model

    func testFileChangeIdentifiable() {
        let c1 = FileChange(filePath: "/a", oldContent: "", newContent: "")
        let c2 = FileChange(filePath: "/a", oldContent: "", newContent: "")
        XCTAssertNotEqual(c1.id, c2.id, "Each FileChange should have a unique ID")
    }

    // MARK: - Edge Cases

    func testSingleCharacterChange() {
        let s = DiffStats.summary(oldText: "a", newText: "b")
        XCTAssertEqual(s.additions, 1)
        XCTAssertEqual(s.deletions, 1)
    }

    func testWhitespaceOnlyChange() {
        let s = DiffStats.summary(oldText: "  hello", newText: "    hello")
        XCTAssertEqual(s.additions, 1)
        XCTAssertEqual(s.deletions, 1)
    }

    func testLargeFileDiffPerformance() {
        // 1000-line file with a change near the end
        let oldLines: [String] = (0..<1000).map { "line \($0)" }
        var newLines = oldLines
        newLines[950] = "CHANGED line 950"

        let old = oldLines.joined(separator: "\n")
        let new = newLines.joined(separator: "\n")

        let s = DiffStats.summary(oldText: old, newText: new)
        XCTAssertEqual(s.additions, 1)
        XCTAssertEqual(s.deletions, 1)
        XCTAssertEqual(s.hunkCount, 1)
    }
}
