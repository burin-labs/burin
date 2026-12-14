import XCTest
@testable import LSPClient

final class LSPWorkspaceEditApplierTests: XCTestCase {

    private func edit(_ sl: Int, _ sc: Int, _ el: Int, _ ec: Int, _ text: String) -> LSPTextEdit {
        LSPTextEdit(
            range: LSPRange(
                start: LSPPosition(line: sl, character: sc),
                end: LSPPosition(line: el, character: ec)
            ),
            newText: text
        )
    }

    func testSingleLineReplacement() {
        let source = "let x = 1\n"
        let result = LSPWorkspaceEditApplier.apply([edit(0, 0, 0, 3, "var")], to: source)
        XCTAssertEqual(result, "var x = 1\n")
    }

    func testMultipleEditsApplyBottomUp() {
        // Two edits on the same line; applying top-down would shift the second
        // edit's offsets. The applier must apply them right-to-left.
        let source = "foo + bar"
        let result = LSPWorkspaceEditApplier.apply(
            [edit(0, 0, 0, 3, "BAZ"), edit(0, 6, 0, 9, "QUX")],
            to: source
        )
        XCTAssertEqual(result, "BAZ + QUX")
    }

    func testMultiLineRangeReplacement() {
        let source = "line one\nline two\nline three\n"
        // Replace from "one" on line 0 through "line" on line 2, collapsing the
        // three lines into one.
        let result = LSPWorkspaceEditApplier.apply([edit(0, 5, 2, 4, "X")], to: source)
        XCTAssertEqual(result, "line X three\n")
    }

    func testCharacterOffsetsAreUTF16CodeUnits() {
        // The 😀 occupies two UTF-16 code units, so the `name` token spans
        // UTF-16 offsets 6..<10 even though it is the 6th Swift Character. A
        // byte- or Character-count applier would corrupt this edit.
        let source = "let 😀name = 1"
        let result = LSPWorkspaceEditApplier.apply([edit(0, 6, 0, 10, "thing")], to: source)
        XCTAssertEqual(result, "let 😀thing = 1")
    }

    func testOutOfBoundsEditIsSkipped() {
        let source = "short\n"
        let result = LSPWorkspaceEditApplier.apply([edit(9, 0, 9, 3, "X")], to: source)
        XCTAssertEqual(result, source)
    }
}
