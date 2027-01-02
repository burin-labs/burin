import AcceptanceSupport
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

    /// Replacing the whole text behind the undo manager left earlier steps
    /// pointing at the wrong place, so an undo could garble the file.
    func testAnOutsideChangeIsOneUndoStepBetweenTheOthers() {
        open("one\n👍 two\nthree\n")
        // Each edit is an event of its own in the app.
        undoHost.manager.groupsByEvent = false
        undoHost.manager.beginUndoGrouping()
        replace(NSRange(location: 14, length: 0), with: "typed ")
        undoHost.manager.endUndoGrouping()
        let typed = textView.string
        let changed = "a new first line\n" + typed.replacingOccurrences(of: "👍", with: "👎")
        received = ""
        undoHost.manager.beginUndoGrouping()
        coordinator.takeOutsideChange(changed)
        undoHost.manager.endUndoGrouping()
        XCTAssertEqual(textView.string, changed)
        XCTAssertEqual(received, "", "the document already has it")
        XCTAssertEqual(coordinator.lineIndex.starts, rebuilt())

        undoHost.manager.undo()
        XCTAssertEqual(textView.string, typed)
        XCTAssertEqual(received, typed)
        undoHost.manager.undo()
        XCTAssertEqual(textView.string, "one\n👍 two\nthree\n")
        undoHost.manager.redo()
        undoHost.manager.redo()
        XCTAssertEqual(textView.string, changed)
    }

    /// Also in the middle of a drag, when the selection grows with every event.
    func testAnOutsideChangeKeepsTheSameTextSelected() {
        open("one\ntwo\nthree\n")
        for (changed, expected) in [
            ("a new line\none\ntwo\nthree\n", "two\nth"),
            ("a new line\none\ntwo\nthree\nmore\n", "two\nth"),
            ("a new line\none\ntwo more\nthree\nmore\n", "two more\nth")
        ] {
            if textView.selectedRange().length == 0 { textView.setSelectedRange(NSRange(location: 4, length: 6)) }
            coordinator.takeOutsideChange(changed)
            XCTAssertEqual((textView.string as NSString).substring(with: textView.selectedRange()), expected)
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

    /// The copy is what gets saved, so it must equal a full conversion after
    /// every kind of edit, in any order.
    func testTextCopyMatchesAFullConversionAfterThousandsOfEdits() throws {
        var random = SeededRandom(state: 20_261_231)
        let pieces = ["x", "\n", "\r\n", "é", "e\u{301}", "👍", "👩‍👩‍👧", "p\nq\r\n\nr", "日本語\n", "\t}", "\u{FEFF}", "🇫🇷"]
            + [String(utf16CodeUnits: [0xD83D], count: 1), String(utf16CodeUnits: [0xDC4D], count: 1)]
        open(String(repeating: "let é = \"👍\"\r\nplain ascii line\n", count: 40))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        let canPaste = pasteboard.setString("x", forType: .string)
        XCTAssertTrue(canPaste, "This login has no clipboard, as over ssh. Pasting was not tested; every other edit was.")
        var counts: [String: Int] = [:]
        var readsWhileTyping = 0
        for step in 0..<5_000 {
            let length = (textView.string as NSString).length
            let at = Int.random(in: 0...length, using: &random)
            let span = NSRange(location: at, length: min(length - at, Int.random(in: 0...6, using: &random)))
            let piece = try XCTUnwrap(pieces.randomElement(using: &random))
            let reads = coordinator.lineIndex.fullReads
            let kind: String
            switch Int.random(in: 0..<100, using: &random) {
            case ..<50:
                kind = "type"
                textView.setSelectedRange(NSRange(location: at, length: 0))
                textView.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0))
            case ..<65:
                kind = "replace"
                replace(span, with: piece)
            case ..<72:
                kind = "undo"
                undoHost.manager.undo()
            case ..<78:
                kind = "redo"
                undoHost.manager.redo()
            case ..<84:
                kind = "delete"
                textView.setSelectedRange(span)
                textView.deleteBackward(nil)
            case ..<90:
                kind = "cursors"
                let spots = Set((0..<4).map { _ in Int.random(in: 0...length, using: &random) }).sorted()
                textView.setBurinSelectedRanges(spots.map { NSRange(location: $0, length: 0) })
                textView.insertText(piece, replacementRange: NSRange(location: NSNotFound, length: 0))
            case ..<94:
                kind = "paste"
                guard canPaste else { break }
                pasteboard.clearContents()
                pasteboard.setString(piece + "pasted\n" + piece, forType: .string)
                textView.setSelectedRange(span)
                XCTAssertTrue(textView.readSelection(from: pasteboard), "the paste was refused")
            case ..<98:
                kind = "compose"
                textView.setSelectedRange(NSRange(location: at, length: 0))
                let whole = NSRange(location: NSNotFound, length: 0)
                textView.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: whole)
                assertCopyIsExact("composing at step \(step)")
                textView.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0), replacementRange: whole)
                assertCopyIsExact("composing at step \(step)")
                textView.insertText("日本", replacementRange: whole)
            default:
                kind = "replace all"
                let all = textView.string.replacingOccurrences(of: "a", with: piece)
                replace(NSRange(location: 0, length: length), with: String(all.prefix(4_000)))
            }
            counts[kind, default: 0] += 1
            assertCopyIsExact("\(kind) at step \(step)")
            if kind == "type" { readsWhileTyping += coordinator.lineIndex.fullReads - reads }
        }
        XCTAssertEqual(counts.count, 9, "\(counts)")
        // Only a letter typed inside an emoji needs the text read again.
        XCTAssertLessThan(readsWhileTyping, (counts["type"] ?? 0) / 10)
        XCTAssertNil(coordinator.lineIndex.correction(of: received))
    }

    func testTypingNeverReadsTheWholeTextAgain() {
        for sample in ["one\ntwo\nthree", "é\n👍 two\nthree"] {
            open(sample)
            let reads = coordinator.lineIndex.fullReads
            for _ in 0..<50 {
                textView.setSelectedRange(NSRange(location: (textView.string as NSString).length - 2, length: 0))
                textView.insertText("x\n", replacementRange: NSRange(location: NSNotFound, length: 0))
                assertCopyIsExact(sample)
            }
            XCTAssertEqual(coordinator.lineIndex.fullReads, reads)
        }
    }

    /// If the copy ever drifts, the text on screen is what gets saved.
    func testSavingWritesTheTextOnScreenWhenTheCopyHasDrifted() {
        open("one\ntwo\n")
        replace(NSRange(location: 0, length: 0), with: "x")
        driftSilently(to: "ONE")
        XCTAssertEqual(coordinator.currentText, "xone\ntwo\n")
        XCTAssertEqual(coordinator.lineIndex.correction(of: received), "ONEe\ntwo\n")
        XCTAssertNil(coordinator.lineIndex.correction(of: coordinator.currentText))
        // A change of length shows up at the next read, without a save.
        textView.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 3), with: "")
        XCTAssertEqual(coordinator.currentText, "e\ntwo\n")
    }

    /// Two panes can show one file. A pane that has drifted must not save its
    /// text over what was typed in the other.
    func testOnlyThePaneTheTextCameFromMayCorrectIt() {
        open("one\ntwo\n")
        replace(NSRange(location: 0, length: 0), with: "x")
        driftSilently(to: "ONE")
        // The other pane has moved the document on; this one is behind.
        XCTAssertNil(coordinator.lineIndex.correction(of: "xone\ntwo\nnewer"))
        // Same text again: the document knows which pane it came from.
        let document = DocumentModel(filePath: "/nonexistent/panes.txt")
        let otherPane = EditorLineIndex()
        document.change(to: "a", basedOn: document.content, by: coordinator.lineIndex)
        XCTAssertTrue(document.textSource === coordinator.lineIndex)
        document.change(to: "a", basedOn: document.content, by: otherPane)
        XCTAssertTrue(document.textSource === otherPane)
        document.change(to: "from an agent", basedOn: document.content)
        XCTAssertNil(document.textSource)
    }

    /// The outline moves its symbols by this until the server answers again.
    func testReportsWhichLineAnEditTouchedAndHowManyItAdded() throws {
        open("one\ntwo\nthree\nfour\n")
        _ = coordinator.lineIndex.takeLineChange()
        for (range, text, line, delta) in [
            (NSRange(location: 5, length: 0), "x", 1, 0),
            (NSRange(location: 5, length: 0), "\n\n", 1, 2),
            (NSRange(location: 0, length: 8), "", 0, -3)
        ] {
            replace(range, with: text)
            let change = try XCTUnwrap(coordinator.lineIndex.takeLineChange())
            XCTAssertEqual(change.line, line)
            XCTAssertEqual(change.delta, delta)
            XCTAssertNil(coordinator.lineIndex.takeLineChange())
        }
        replace(NSRange(location: 0, length: 0), with: "a")
        replace(NSRange(location: 0, length: 0), with: "b")
        XCTAssertNil(coordinator.lineIndex.takeLineChange(), "two edits have no one line")
    }

    /// An edit the index never hears about, of the same length.
    private func driftSilently(to text: String) {
        textView.delegate = nil
        textView.textStorage?.delegate = nil
        textView.textStorage?.replaceCharacters(in: NSRange(location: 0, length: (text as NSString).length), with: text)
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

    // MARK: - Commands on the caret's line

    /// A text, a caret position in it, and the line that is on, counted from 0.
    private static let carets: [(text: String, caret: Int, line: Int)] = [
        ("one\ntwo\n\nfour", 0, 0),
        ("one\ntwo\n\nfour", 2, 0),
        ("one\ntwo\n\nfour", 3, 0),
        ("one\ntwo\n\nfour", 4, 1),
        ("one\ntwo\n\nfour", 6, 1),
        ("one\ntwo\n\nfour", 7, 1),
        ("one\ntwo\n\nfour", 8, 2), // an empty line
        ("one\ntwo\n\nfour", 13, 3), // the end, without a line break
        ("one\ntwo\n", 8, 2), // the end, after a line break
        ("one\r\ntwo\r\n\r\nfour\r\n", 3, 0),
        ("one\r\ntwo\r\n\r\nfour\r\n", 5, 1),
        ("one\r\ntwo\r\n\r\nfour\r\n", 7, 1),
        ("one\r\ntwo\r\n\r\nfour\r\n", 8, 1),
        ("one\r\ntwo\r\n\r\nfour\r\n", 10, 2),
        ("one\r\ntwo\r\n\r\nfour\r\n", 16, 3),
        ("one\r\ntwo\r\n\r\nfour\r\n", 18, 4),
        ("", 0, 0)
    ]

    func testABreakpointGoesOnTheCaretsLine() {
        for (text, caret, line) in Self.carets {
            open(text)
            textView.setSelectedRange(NSRange(location: caret, length: 0))
            var lines: [Int] = []
            coordinator.breakpointCommandHandler = { lines.append($0) }
            XCTAssertTrue(coordinator.perform(.toggleBreakpoint, in: textView))
            XCTAssertEqual(lines, [line + 1], "\(caret) in \(text.debugDescription)")
        }
    }

    func testFoldingActsOnTheCaretsLine() {
        for (text, caret, line) in Self.carets {
            open(text)
            let gutter = GutterView(textView: textView, scrollView: NSScrollView())
            var lines: [Int] = []
            gutter.onFoldToggle = { lines.append($0) }
            coordinator.gutterView = gutter
            let count = coordinator.lineIndex.starts.count
            coordinator.foldRanges = (0..<count).map { FoldRange(startLine: $0, endLine: $0 + 1, kind: .braces) }
            textView.setSelectedRange(NSRange(location: caret, length: 0))
            XCTAssertTrue(coordinator.perform(.foldAtCursor, in: textView))
            coordinator.foldedLines = [line]
            XCTAssertTrue(coordinator.perform(.unfoldAtCursor, in: textView))
            XCTAssertEqual(lines, [line, line], "\(caret) in \(text.debugDescription)")
        }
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
        coordinator.documentText = content
        // Read once, so the next edit is applied to the copy already held.
        XCTAssertEqual(coordinator.currentText, content)
    }

    private func assertCopyIsExact(_ edit: String, line: UInt = #line) {
        // String(decoding:) is the reference; the editor has its own conversion.
        let actual = String(decoding: Array(textView.string.utf16), as: UTF16.self)
        guard Array(coordinator.currentText.utf8) != Array(actual.utf8) else { return }
        XCTFail("the copy differs after \(edit)", line: line)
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

/// The same edits on every run, so a failure can be repeated.
private struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// A text view finds its undo manager through the responder chain; this stands
/// in for the window, so no window is needed.
private final class UndoHost: NSView {
    let manager = UndoManager()
    override var undoManager: UndoManager? { manager }
}
