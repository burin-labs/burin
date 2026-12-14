import XCTest
@testable import BurinApp

final class AgentDiffTests: XCTestCase {

    // MARK: - Identical Files

    func testIdenticalFilesProduceNoHunks() {
        let text = "line1\nline2\nline3\nline4\nline5"
        let hunks = DiffEngine.diff(oldText: text, newText: text, contextLines: 2)
        XCTAssertTrue(hunks.isEmpty, "Identical files should produce no hunks")
    }

    func testIdenticalSingleLine() {
        let hunks = DiffEngine.diff(oldText: "hello", newText: "hello", contextLines: 2)
        XCTAssertTrue(hunks.isEmpty)
    }

    // MARK: - Single Line Change

    func testSingleLineChange() {
        let old = "aaa\nbbb\nccc"
        let new = "aaa\nBBB\nccc"
        let hunks = DiffEngine.diff(oldText: old, newText: new, contextLines: 2)

        XCTAssertEqual(hunks.count, 1)
        let additions = hunks.flatMap(\.lines).filter { $0.type == .addition }
        let deletions = hunks.flatMap(\.lines).filter { $0.type == .deletion }
        XCTAssertEqual(additions.count, 1)
        XCTAssertEqual(deletions.count, 1)
        XCTAssertEqual(deletions[0].text, "bbb")
        XCTAssertEqual(additions[0].text, "BBB")
    }

    // MARK: - Multi-Line Insertion

    func testMultiLineInsertion() {
        let old = "line1\nline3"
        let new = "line1\nline2a\nline2b\nline3"
        let hunks = DiffEngine.diff(oldText: old, newText: new, contextLines: 2)

        XCTAssertFalse(hunks.isEmpty)
        let additions = hunks.flatMap(\.lines).filter { $0.type == .addition }
        let deletions = hunks.flatMap(\.lines).filter { $0.type == .deletion }
        XCTAssertEqual(additions.count, 2)
        XCTAssertEqual(additions[0].text, "line2a")
        XCTAssertEqual(additions[1].text, "line2b")
        XCTAssertEqual(deletions.count, 0)
    }

    func testInsertionAtEnd() {
        let old = "a\nb"
        let new = "a\nb\nc\nd"
        let hunks = DiffEngine.diff(oldText: old, newText: new, contextLines: 2)

        let additions = hunks.flatMap(\.lines).filter { $0.type == .addition }
        XCTAssertEqual(additions.count, 2)
        XCTAssertEqual(additions[0].text, "c")
        XCTAssertEqual(additions[1].text, "d")
    }

    // MARK: - Multi-Line Deletion

    func testMultiLineDeletion() {
        let old = "line1\nline2\nline3\nline4"
        let new = "line1\nline4"
        let hunks = DiffEngine.diff(oldText: old, newText: new, contextLines: 2)

        let deletions = hunks.flatMap(\.lines).filter { $0.type == .deletion }
        let additions = hunks.flatMap(\.lines).filter { $0.type == .addition }
        XCTAssertEqual(deletions.count, 2)
        XCTAssertEqual(deletions[0].text, "line2")
        XCTAssertEqual(deletions[1].text, "line3")
        XCTAssertEqual(additions.count, 0)
    }

    func testDeletionAtBeginning() {
        let old = "a\nb\nc\nd"
        let new = "c\nd"
        let hunks = DiffEngine.diff(oldText: old, newText: new, contextLines: 2)

        let deletions = hunks.flatMap(\.lines).filter { $0.type == .deletion }
        XCTAssertEqual(deletions.count, 2)
        XCTAssertEqual(deletions[0].text, "a")
        XCTAssertEqual(deletions[1].text, "b")
    }

    // MARK: - Multiple Hunks

    func testMultipleHunksInOneFile() {
        // Create a file with changes far apart so they form separate hunks
        var oldLines: [String] = []
        var newLines: [String] = []
        for i in 0..<50 {
            oldLines.append("line \(i)")
            if i == 5 {
                newLines.append("CHANGED 5")
            } else if i == 45 {
                newLines.append("CHANGED 45")
            } else {
                newLines.append("line \(i)")
            }
        }

        let old = oldLines.joined(separator: "\n")
        let new = newLines.joined(separator: "\n")
        let hunks = DiffEngine.diff(oldText: old, newText: new, contextLines: 2)

        XCTAssertEqual(hunks.count, 2, "Two distant changes should produce two separate hunks")

        // Verify each hunk has the right change
        let firstHunkDeletions = hunks[0].lines.filter { $0.type == .deletion }
        XCTAssertEqual(firstHunkDeletions.first?.text, "line 5")

        let secondHunkDeletions = hunks[1].lines.filter { $0.type == .deletion }
        XCTAssertEqual(secondHunkDeletions.first?.text, "line 45")
    }

    // MARK: - Empty File to Content

    func testEmptyFileToContent() {
        let hunks = DiffEngine.diff(oldText: "", newText: "new line 1\nnew line 2\nnew line 3", contextLines: 2)

        XCTAssertFalse(hunks.isEmpty)
        let additions = hunks.flatMap(\.lines).filter { $0.type == .addition }
        XCTAssertEqual(additions.count, 3)
        XCTAssertEqual(additions[0].text, "new line 1")
    }

    // MARK: - Content to Empty File

    func testContentToEmptyFile() {
        let hunks = DiffEngine.diff(oldText: "old line 1\nold line 2\nold line 3", newText: "", contextLines: 2)

        XCTAssertFalse(hunks.isEmpty)
        let deletions = hunks.flatMap(\.lines).filter { $0.type == .deletion }
        XCTAssertEqual(deletions.count, 3)
        XCTAssertEqual(deletions[0].text, "old line 1")
    }

    // MARK: - Both Empty

    func testBothEmpty() {
        let hunks = DiffEngine.diff(oldText: "", newText: "", contextLines: 2)
        XCTAssertTrue(hunks.isEmpty)
    }

    // MARK: - Context Lines

    func testContextLinesRespected() {
        let old = "a\nb\nc\nd\ne\nf\ng\nh\ni\nj"
        let new = "a\nb\nc\nd\nE\nf\ng\nh\ni\nj"
        let hunks = DiffEngine.diff(oldText: old, newText: new, contextLines: 2)

        XCTAssertEqual(hunks.count, 1)
        let contextLines = hunks[0].lines.filter { $0.type == .context }
        // With 2 context lines, should have 2 before and 2 after the change
        XCTAssertTrue(contextLines.count <= 4, "Should have at most 4 context lines (2 before + 2 after)")
        XCTAssertTrue(contextLines.count >= 2, "Should have at least 2 context lines")
    }

    // MARK: - Line Numbers

    func testLineNumbersCorrect() {
        let old = "a\nb\nc"
        let new = "a\nX\nc"
        let hunks = DiffEngine.diff(oldText: old, newText: new, contextLines: 2)

        let allLines = hunks.flatMap(\.lines)
        let deletion = allLines.first { $0.type == .deletion }
        XCTAssertEqual(deletion?.oldLineNumber, 2)
        XCTAssertNil(deletion?.newLineNumber)

        let addition = allLines.first { $0.type == .addition }
        XCTAssertNil(addition?.oldLineNumber)
        XCTAssertEqual(addition?.newLineNumber, 2)
    }

    // MARK: - Hunk Stats

    func testHunkAdditionDeletionCounts() {
        let old = "a\nb\nc"
        let new = "a\nX\nY\nc"
        let hunks = DiffEngine.diff(oldText: old, newText: new, contextLines: 2)

        XCTAssertEqual(hunks.count, 1)
        XCTAssertEqual(hunks[0].deletionCount, 1)
        XCTAssertEqual(hunks[0].additionCount, 2)
    }

    // MARK: - FileChange Model

    func testFileChangeFileName() {
        let change = FileChange(filePath: "/Users/dev/project/Sources/main.swift", oldContent: "", newContent: "")
        XCTAssertEqual(change.fileName, "main.swift")
    }

    func testFileChangeDefaultStatus() {
        let change = FileChange(filePath: "/tmp/test.txt", oldContent: "old", newContent: "new")
        switch change.status {
        case .pending: break // expected
        default: XCTFail("Default status should be pending")
        }
    }

    func testFileChangeDirectory() {
        let change = FileChange(filePath: "/Users/dev/project/Sources/Views/main.swift", oldContent: "", newContent: "")
        // Should show last two directory components
        XCTAssertEqual(change.fileDirectory, "Sources/Views")
    }

    // MARK: - Diff line text matches line numbers

    func testDiffLineTextMatchesLineNumber() {
        // Ensure the displayed text corresponds to the line number shown
        let old = "line1\nline2\nline3\nline4\nline5"
        let new = "line1\nline2\nNEW\nline4\nline5"
        let hunks = DiffEngine.diff(oldText: old, newText: new, contextLines: 2)

        let allLines = hunks.flatMap(\.lines)
        // Every line with an oldLineNumber should have the correct text from old
        let oldLines = old.components(separatedBy: "\n")
        for line in allLines where line.oldLineNumber != nil {
            let idx = line.oldLineNumber! - 1
            if line.type == .deletion || line.type == .context {
                XCTAssertEqual(line.text, oldLines[idx],
                    "Line number \(line.oldLineNumber!) should show '\(oldLines[idx])' but got '\(line.text)'")
            }
        }

        // Every line with a newLineNumber should have correct text from new
        let newLines = new.components(separatedBy: "\n")
        for line in allLines where line.newLineNumber != nil {
            let idx = line.newLineNumber! - 1
            if line.type == .addition || line.type == .context {
                XCTAssertEqual(line.text, newLines[idx],
                    "New line \(line.newLineNumber!) should show '\(newLines[idx])' but got '\(line.text)'")
            }
        }
    }

    func testDiffLineNumbersConsistentWithLargeFile() {
        // Test with a larger file where the edit is deep inside
        let oldLines = (1...100).map { "line \($0)" }
        var newLines = oldLines
        newLines[49] = "MODIFIED LINE 50" // edit at line 50

        let old = oldLines.joined(separator: "\n")
        let new = newLines.joined(separator: "\n")
        let hunks = DiffEngine.diff(oldText: old, newText: new, contextLines: 2)

        XCTAssertEqual(hunks.count, 1)
        let deletion = hunks[0].lines.first { $0.type == .deletion }
        XCTAssertEqual(deletion?.text, "line 50")
        XCTAssertEqual(deletion?.oldLineNumber, 50)

        let addition = hunks[0].lines.first { $0.type == .addition }
        XCTAssertEqual(addition?.text, "MODIFIED LINE 50")
        XCTAssertEqual(addition?.newLineNumber, 50)
    }
}
