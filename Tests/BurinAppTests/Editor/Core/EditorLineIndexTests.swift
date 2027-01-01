import AppKit
import SwiftUI
import XCTest
@testable import BurinApp

/// The maintained line index drives the gutter numbers, caret position, sticky
/// headers and line count. One wrong shift would misplace all of them until the
/// file is reopened, so every edit is checked against an index built from
/// scratch, along with what the document received.
@MainActor
final class EditorLineIndexTests: XCTestCase {
    private var textView: NativeEditorTextView!
    private var coordinator: NativeCodeEditorView.Coordinator!
    private var undoHost: UndoHost!
    private var received = ""

    private static let samples = [
        "",
        "\n",
        "one",
        "one\ntwo\nthree",
        "one\ntwo\n",
        "one\r\ntwo\r\n\r\nthree\r\n",
        "a = \"👩‍👩‍👧 e\u{301}\"\nb = \"🇫🇷\"\n\nc\n",
        "ours\n<<<<<<< HEAD\nmine\n=======\ntheirs\n>>>>>>> branch\nend\n"
    ]

    private static let insertions = ["x", "\n", "\r\n", "👩‍👩‍👧", "\u{301}", "p\nq\r\n\nr", ""]

    func testIndexMatchesARebuildAfterEditsAnywhere() {
        for sample in Self.samples {
            for insertion in Self.insertions {
                let length = (sample as NSString).length
                for location in Set([0, length / 2, length]) {
                    for removed in Set([0, min(1, length - location), length - location]) {
                        open(sample)
                        replace(NSRange(location: location, length: removed), with: insertion)
                        assertInStep("\(sample.debugDescription) at \(location)-\(removed) with \(insertion.debugDescription)")
                    }
                }
            }
        }
    }

    func testIndexFollowsUndoAndRedo() {
        for sample in Self.samples {
            open(sample)
            let middle = (sample as NSString).length / 2
            replace(NSRange(location: middle, length: 0), with: "p\r\nq\n👩‍👩‍👧\n")
            let edited = textView.string

            undoHost.manager.undo()
            XCTAssertEqual(textView.string, sample)
            assertInStep("undo in \(sample.debugDescription)")

            undoHost.manager.redo()
            XCTAssertEqual(textView.string, edited)
            assertInStep("redo in \(sample.debugDescription)")
        }
    }

    func testIndexFollowsSeveralEditsInOneTransaction() {
        open("one\ntwo\nthree\nfour\n")
        textView.textStorage?.beginEditing()
        textView.textStorage?.replaceCharacters(in: NSRange(location: 14, length: 4), with: "4\n4")
        textView.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 4), with: "")
        // Unreported changes: readers must still get the storage's real lines.
        XCTAssertEqual(coordinator.currentLineStarts, rebuilt())
        textView.textStorage?.endEditing()
        XCTAssertEqual(coordinator.lineIndex.starts, rebuilt())
    }

    func testIndexFollowsTextSetFromTheDocument() {
        open("one\ntwo")
        textView.string = "reloaded\r\nfrom\ndisk\n"
        XCTAssertEqual(coordinator.lineIndex.starts, rebuilt())
        XCTAssertEqual(coordinator.currentText, textView.string)
    }

    /// The document can change before the editor has caught up.
    func testStartsForOtherTextAreScannedFromThatText() {
        open("one\ntwo")
        _ = coordinator.currentText
        XCTAssertEqual(coordinator.lineIndex.starts(for: "a\nb\nc"), [0, 2, 4])
        XCTAssertEqual(coordinator.lineIndex.starts(for: "one\ntwo"), [0, 4])
    }

    /// CRLF is one Swift character, so splitting on "\n" saw one long line.
    func testStickyHeadersReadTheirLineFromAWindowsFile() {
        let content = "class A {\r\n  func b() {\r\n    x\r\n    y\r\n  }\r\n}\r\n"
        let headers = StickyScrollProvider.computeStickyHeaders(
            for: 4,
            content: content,
            lineStarts: NativeEditorSelectionEngine.lineStarts(in: content as NSString),
            cachedScopes: nil,
            foldRanges: [
                FoldRange(startLine: 0, endLine: 5, kind: .braces),
                FoldRange(startLine: 1, endLine: 4, kind: .braces)
            ]
        )
        XCTAssertEqual(headers.map(\.text), ["class A {", "  func b() {"])
    }

    func testUnsavedStateAndConflictMarkersFollowEveryEdit() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("line-index-\(UUID().uuidString).txt")
        try "é\n".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let document = DocumentModel(filePath: url.path)
        defer { document.stopWatching() }

        XCTAssertFalse(document.hasUnsavedChanges)
        document.change(to: "é\n<<<<<<< a\n=======\n", basedOn: document.content)
        XCTAssertTrue(document.hasUnsavedChanges)
        XCTAssertFalse(document.hasMergeConflictMarkers)
        document.change(to: document.content + ">>>>>>> b\n", basedOn: document.content)
        XCTAssertTrue(document.hasMergeConflictMarkers)
        document.change(to: "", basedOn: document.content)
        XCTAssertTrue(document.hasUnsavedChanges)
        XCTAssertFalse(document.hasMergeConflictMarkers)
        document.change(to: "é\n", basedOn: document.content)
        XCTAssertFalse(document.hasUnsavedChanges)
    }

    // MARK: - Support

    private func open(_ content: String) {
        received = content
        coordinator = NativeCodeEditorView.Coordinator(
            text: Binding(get: { [unowned self] in received }, set: { [unowned self] in received = $0 }),
            gutterData: GutterData()
        )
        undoHost = UndoHost(frame: .zero)
        textView = NativeEditorTextView(usingTextLayoutManager: false)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.string = content
        textView.editorCoordinator = coordinator
        textView.delegate = coordinator
        undoHost.addSubview(textView)
        coordinator.textView = textView
    }

    private func replace(_ range: NSRange, with text: String) {
        guard textView.shouldChangeText(in: range, replacementString: text) else {
            return XCTFail("the edit was refused")
        }
        textView.replaceCharacters(in: range, with: text)
        textView.didChangeText()
    }

    private func rebuilt() -> [Int] {
        NativeEditorSelectionEngine.lineStarts(in: textView.string as NSString)
    }

    private func assertInStep(_ edit: String, line: UInt = #line) {
        XCTAssertEqual(coordinator.lineIndex.starts, rebuilt(), edit, line: line)
        XCTAssertEqual(coordinator.lineIndex.length, (textView.string as NSString).length, edit, line: line)
        XCTAssertEqual(Array(received.utf16), Array(textView.string.utf16), edit, line: line)
    }
}

/// A text view finds its undo manager through the responder chain; this stands
/// in for the window, so no window is needed.
private final class UndoHost: NSView {
    let manager = UndoManager()
    override var undoManager: UndoManager? { manager }
}
