import XCTest
@testable import BurinApp

/// Two windows can show one file. They share its text and nothing else.
@MainActor
final class TwoWindowEditingTests: XCTestCase {
    private var windows: [MountedEditorWindow] = []

    override func tearDown() async throws {
        for window in windows.reversed() {
            window.services.documents.all.values.forEach { $0.reloadFromDiskSync() }
            window.close()
        }
        windows = []
    }

    func testTypingInOneWindowLeavesTheOthersCaretAndScrollAlone() throws {
        let lines = (1...400).map { "line \($0)" }
        let first = try MountedEditorWindow(files: ["shared.txt": lines.joined(separator: "\n")], opensProject: false)
        let second = try MountedEditorWindow(beside: first, opensProject: false)
        windows = [first, second]
        for window in windows { window.settle(1) }
        first.open("shared.txt")
        XCTAssertTrue(second.wait { second.textView != nil })
        let (typed, watched) = (try XCTUnwrap(first.textView), try XCTUnwrap(second.textView))
        func start(ofLine line: Int) -> Int { (watched.string as NSString).range(of: "line \(line)\n").location }
        func topLine() -> String {
            let top = watched.characterIndexForInsertion(at: CGPoint(x: 40, y: watched.visibleRect.minY + 4))
            let text = watched.string as NSString
            return text.substring(with: text.lineRange(for: NSRange(location: top, length: 0)))
        }

        typed.setSelectedRange(NSRange(location: start(ofLine: 5), length: 0))
        watched.setSelectedRange(NSRange(location: start(ofLine: 300), length: 0))
        watched.scrollRangeToVisible(watched.selectedRange())
        second.settle(0.5)
        XCTAssertEqual(first.services.caret.line, 5)
        XCTAssertEqual(second.services.caret.line, 300)
        let top = topLine()
        XCTAssertGreaterThan(watched.visibleRect.minY, 1000, "the second window never scrolled")

        typed.insertText("new\n", replacementRange: typed.selectedRange())
        XCTAssertTrue(second.wait(5) { watched.string == typed.string }, "the other window kept the old text")
        second.settle(0.5)
        XCTAssertEqual(watched.selectedRange().location, start(ofLine: 300), "the caret left its line")
        XCTAssertEqual(second.services.caret.line, 301)
        XCTAssertEqual(first.services.caret.line, 6)
        XCTAssertEqual(topLine(), top, "the text scrolled")

        // Undo in the other window takes the edit back in both.
        let undo = try XCTUnwrap(watched.undoManager)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        XCTAssertTrue(first.wait(5) { typed.string == lines.joined(separator: "\n") })
        XCTAssertEqual(watched.string, typed.string)
        // Then typing on in the first and undoing there still lands in the right place.
        typed.setSelectedRange(NSRange(location: 0, length: 0))
        typed.insertText("top ", replacementRange: typed.selectedRange())
        XCTAssertTrue(second.wait(5) { watched.string.hasPrefix("top line 1\n") })
        typed.undoManager?.undo()
        XCTAssertTrue(second.wait(5) { watched.string == lines.joined(separator: "\n") }, String(watched.string.prefix(40)))
    }
}
