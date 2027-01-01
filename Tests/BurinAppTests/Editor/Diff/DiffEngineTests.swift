import BurinCore
import XCTest
@testable import BurinApp

final class DiffEngineTests: XCTestCase {

    // MARK: - Empty Inputs

    func testBothEmpty() {
        let hunks = DiffEngine.diff(oldText: "", newText: "")
        XCTAssertTrue(hunks.isEmpty, "No hunks expected when both inputs are empty")
    }

    func testOldEmptyNewHasContent() {
        let hunks = DiffEngine.diff(oldText: "", newText: "line1\nline2\nline3")
        XCTAssertFalse(hunks.isEmpty, "Should produce hunks for pure addition")

        let additions = hunks.flatMap(\.lines).filter { $0.type == .addition }
        XCTAssertEqual(additions.count, 3, "All three lines should be additions")
        XCTAssertEqual(additions[0].text, "line1")
        XCTAssertEqual(additions[1].text, "line2")
        XCTAssertEqual(additions[2].text, "line3")
    }

    func testNewEmptyOldHasContent() {
        let hunks = DiffEngine.diff(oldText: "line1\nline2\nline3", newText: "")
        XCTAssertFalse(hunks.isEmpty, "Should produce hunks for pure deletion")

        let deletions = hunks.flatMap(\.lines).filter { $0.type == .deletion }
        XCTAssertEqual(deletions.count, 3, "All three lines should be deletions")
        XCTAssertEqual(deletions[0].text, "line1")
    }

    // MARK: - Identical Inputs

    func testIdenticalSingleLine() {
        let hunks = DiffEngine.diff(oldText: "hello", newText: "hello")
        XCTAssertTrue(hunks.isEmpty, "No hunks when texts are identical")
    }

    func testIdenticalMultiLine() {
        let text = "line1\nline2\nline3\nline4"
        let hunks = DiffEngine.diff(oldText: text, newText: text)
        XCTAssertTrue(hunks.isEmpty, "No hunks when multi-line texts are identical")
    }

    // MARK: - Single Line Change

    func testSingleLineModification() {
        let old = "line1\nline2\nline3"
        let new = "line1\nmodified\nline3"
        let hunks = DiffEngine.diff(oldText: old, newText: new)

        XCTAssertFalse(hunks.isEmpty)

        let allLines = hunks.flatMap(\.lines)
        let deletions = allLines.filter { $0.type == .deletion }
        let additions = allLines.filter { $0.type == .addition }

        XCTAssertEqual(deletions.count, 1)
        XCTAssertEqual(deletions[0].text, "line2")

        XCTAssertEqual(additions.count, 1)
        XCTAssertEqual(additions[0].text, "modified")
    }

    func testFirstLineChange() {
        let old = "alpha\nbeta\ngamma"
        let new = "ALPHA\nbeta\ngamma"
        let hunks = DiffEngine.diff(oldText: old, newText: new)

        let deletions = hunks.flatMap(\.lines).filter { $0.type == .deletion }
        let additions = hunks.flatMap(\.lines).filter { $0.type == .addition }
        XCTAssertEqual(deletions.count, 1)
        XCTAssertEqual(deletions[0].text, "alpha")
        XCTAssertEqual(additions.count, 1)
        XCTAssertEqual(additions[0].text, "ALPHA")
    }

    func testLastLineChange() {
        let old = "alpha\nbeta\ngamma"
        let new = "alpha\nbeta\nGAMMA"
        let hunks = DiffEngine.diff(oldText: old, newText: new)

        let deletions = hunks.flatMap(\.lines).filter { $0.type == .deletion }
        let additions = hunks.flatMap(\.lines).filter { $0.type == .addition }
        XCTAssertEqual(deletions.count, 1)
        XCTAssertEqual(deletions[0].text, "gamma")
        XCTAssertEqual(additions.count, 1)
        XCTAssertEqual(additions[0].text, "GAMMA")
    }

    // MARK: - Multi-Line Additions

    func testMultiLineAddition() {
        let old = "line1\nline3"
        let new = "line1\nline2a\nline2b\nline3"
        let hunks = DiffEngine.diff(oldText: old, newText: new)

        let additions = hunks.flatMap(\.lines).filter { $0.type == .addition }
        XCTAssertEqual(additions.count, 2)
        XCTAssertEqual(additions[0].text, "line2a")
        XCTAssertEqual(additions[1].text, "line2b")

        let deletions = hunks.flatMap(\.lines).filter { $0.type == .deletion }
        XCTAssertEqual(deletions.count, 0, "No deletions expected for pure additions")
    }

    func testAdditionAtEnd() {
        let old = "line1\nline2"
        let new = "line1\nline2\nline3\nline4"
        let hunks = DiffEngine.diff(oldText: old, newText: new)

        let additions = hunks.flatMap(\.lines).filter { $0.type == .addition }
        XCTAssertEqual(additions.count, 2)
        XCTAssertEqual(additions[0].text, "line3")
        XCTAssertEqual(additions[1].text, "line4")
    }

    func testAdditionAtBeginning() {
        let old = "line2\nline3"
        let new = "line0\nline1\nline2\nline3"
        let hunks = DiffEngine.diff(oldText: old, newText: new)

        let additions = hunks.flatMap(\.lines).filter { $0.type == .addition }
        XCTAssertEqual(additions.count, 2)
        XCTAssertEqual(additions[0].text, "line0")
        XCTAssertEqual(additions[1].text, "line1")
    }

    // MARK: - Multi-Line Deletions

    func testMultiLineDeletion() {
        let old = "line1\nline2a\nline2b\nline3"
        let new = "line1\nline3"
        let hunks = DiffEngine.diff(oldText: old, newText: new)

        let deletions = hunks.flatMap(\.lines).filter { $0.type == .deletion }
        XCTAssertEqual(deletions.count, 2)
        XCTAssertEqual(deletions[0].text, "line2a")
        XCTAssertEqual(deletions[1].text, "line2b")

        let additions = hunks.flatMap(\.lines).filter { $0.type == .addition }
        XCTAssertEqual(additions.count, 0)
    }

    // MARK: - Mixed Changes

    func testMixedChanges() {
        let old = "aaa\nbbb\nccc\nddd\neee"
        let new = "aaa\nBBB\nccc\nfff\neee"
        let hunks = DiffEngine.diff(oldText: old, newText: new)

        let allLines = hunks.flatMap(\.lines)
        let deletions = allLines.filter { $0.type == .deletion }
        let additions = allLines.filter { $0.type == .addition }

        XCTAssertEqual(deletions.count, 2, "bbb and ddd should be deleted")
        XCTAssertEqual(additions.count, 2, "BBB and fff should be added")

        XCTAssertTrue(deletions.contains { $0.text == "bbb" })
        XCTAssertTrue(deletions.contains { $0.text == "ddd" })
        XCTAssertTrue(additions.contains { $0.text == "BBB" })
        XCTAssertTrue(additions.contains { $0.text == "fff" })
    }

    func testCompleteReplacement() {
        let old = "old1\nold2\nold3"
        let new = "new1\nnew2\nnew3"
        let hunks = DiffEngine.diff(oldText: old, newText: new)

        let deletions = hunks.flatMap(\.lines).filter { $0.type == .deletion }
        let additions = hunks.flatMap(\.lines).filter { $0.type == .addition }

        XCTAssertEqual(deletions.count, 3)
        XCTAssertEqual(additions.count, 3)
    }

    // MARK: - Context Lines

    func testContextLinesPresent() {
        let old = "a\nb\nc\nd\ne\nf\ng"
        let new = "a\nb\nc\nD\ne\nf\ng"
        let hunks = DiffEngine.diff(oldText: old, newText: new, contextLines: 2)

        XCTAssertEqual(hunks.count, 1)
        let contextLines = hunks[0].lines.filter { $0.type == .context }
        // Should have context before and after the change
        XCTAssertTrue(contextLines.count >= 2, "Should have at least 2 context lines around the change")
    }

    // MARK: - Line Numbers

    func testLineNumbersCorrect() {
        let old = "a\nb\nc"
        let new = "a\nX\nc"
        let hunks = DiffEngine.diff(oldText: old, newText: new)

        let allLines = hunks.flatMap(\.lines)

        // The deletion of "b" should have oldLineNumber=2
        let deletion = allLines.first { $0.type == .deletion }
        XCTAssertNotNil(deletion)
        XCTAssertEqual(deletion?.oldLineNumber, 2)
        XCTAssertNil(deletion?.newLineNumber)

        // The addition of "X" should have newLineNumber=2
        let addition = allLines.first { $0.type == .addition }
        XCTAssertNotNil(addition)
        XCTAssertNil(addition?.oldLineNumber)
        XCTAssertEqual(addition?.newLineNumber, 2)
    }

    // MARK: - Large File Diff

    func testLargeFileDiff() {
        // Generate a 500-line file with a change in the middle
        var oldLines: [String] = []
        var newLines: [String] = []
        for i in 0..<500 {
            oldLines.append("line \(i)")
            if i == 250 {
                newLines.append("CHANGED line 250")
            } else {
                newLines.append("line \(i)")
            }
        }

        let old = oldLines.joined(separator: "\n")
        let new = newLines.joined(separator: "\n")
        let hunks = DiffEngine.diff(oldText: old, newText: new)

        XCTAssertEqual(hunks.count, 1, "One change in the middle should produce one hunk")

        let deletions = hunks.flatMap(\.lines).filter { $0.type == .deletion }
        let additions = hunks.flatMap(\.lines).filter { $0.type == .addition }
        XCTAssertEqual(deletions.count, 1)
        XCTAssertEqual(additions.count, 1)
        XCTAssertEqual(deletions[0].text, "line 250")
        XCTAssertEqual(additions[0].text, "CHANGED line 250")
    }

    func testLargeFileMultipleChanges() {
        // 200 lines, changes at lines 20 and 180 (far apart, should produce 2 hunks)
        var oldLines: [String] = []
        var newLines: [String] = []
        for i in 0..<200 {
            oldLines.append("line \(i)")
            if i == 20 || i == 180 {
                newLines.append("CHANGED \(i)")
            } else {
                newLines.append("line \(i)")
            }
        }

        let old = oldLines.joined(separator: "\n")
        let new = newLines.joined(separator: "\n")
        let hunks = DiffEngine.diff(oldText: old, newText: new, contextLines: 3)

        XCTAssertEqual(hunks.count, 2, "Two distant changes should produce two hunks")
    }

    // MARK: - Shared edit script

    func testEditScriptIdentical() {
        let ops = DiffEngine.editScript(old: ["a", "b"], new: ["a", "b"])
        let equals = ops.filter { if case .equal = $0 { return true } else { return false } }
        XCTAssertEqual(equals.count, 2, "All lines should be equal ops")
    }

    // MARK: - DiffHunk Properties

    func testEditScriptPreservesBothSequencesAndCoordinates() {
        // Repeated values make offset mistakes invisible to simple count assertions.
        let samples = [[], [""], ["a"], ["a", "a"], ["b", "a", "b"], ["界", "🌱", ""]]
        for old in samples {
            for new in samples {
                var oldIndex = 0
                var newIndex = 0
                for operation in DiffEngine.editScript(old: old, new: new) {
                    switch operation {
                    case .equal(let before, let after):
                        XCTAssertEqual(before, oldIndex)
                        XCTAssertEqual(after, newIndex)
                        XCTAssertEqual(old[before], new[after])
                        oldIndex += 1
                        newIndex += 1
                    case .delete(let before):
                        XCTAssertEqual(before, oldIndex)
                        oldIndex += 1
                    case .insert(let after):
                        XCTAssertEqual(after, newIndex)
                        newIndex += 1
                    }
                }
                XCTAssertEqual(oldIndex, old.count)
                XCTAssertEqual(newIndex, new.count)
            }
        }
    }

    func testDiffHunkIdentifiable() {
        let hunk1 = DiffHunk(lines: [], oldStart: 1, newStart: 1)
        let hunk2 = DiffHunk(lines: [], oldStart: 1, newStart: 1)
        XCTAssertNotEqual(hunk1.id, hunk2.id, "Each hunk should have a unique ID")
    }

    func testDiffHunkHasChanges() {
        let contextOnly = DiffHunk(
            lines: [DiffLine(type: .context, text: "x", oldLineNumber: 1, newLineNumber: 1)],
            oldStart: 1,
            newStart: 1
        )
        XCTAssertFalse(contextOnly.hasChanges)

        let withAddition = DiffHunk(
            lines: [DiffLine(type: .addition, text: "x", oldLineNumber: nil, newLineNumber: 1)],
            oldStart: 1,
            newStart: 1
        )
        XCTAssertTrue(withAddition.hasChanges)
    }

    // MARK: - PendingEdit Model

    func testPendingEditFileName() {
        let edit = PendingEdit(
            filePath: "/Users/dev/project/Sources/main.swift",
            oldContent: "",
            newContent: "",
            toolName: "search_replace", writer: .person()
        )
        XCTAssertEqual(edit.fileName, "main.swift")
    }

    func testPendingEditDefaultStatus() {
        let edit = PendingEdit(
            filePath: "/tmp/test.txt",
            oldContent: "old",
            newContent: "new",
            toolName: "write_file", writer: .person()
        )
        XCTAssertEqual(edit.status, .pending)
    }

    func testPendingEditEquality() {
        let edit1 = PendingEdit(filePath: "/a", oldContent: "x", newContent: "y", toolName: "t", writer: .person())
        // Same instance should be equal
        XCTAssertEqual(edit1, edit1)
        // Different IDs mean they are not equal (each PendingEdit has a unique UUID)
        let edit3 = PendingEdit(filePath: "/a", oldContent: "x", newContent: "y", toolName: "t", writer: .person())
        XCTAssertNotEqual(edit1, edit3)
    }
}
