import SwiftUI
import XCTest
@testable import BurinApp

/// Panes showing one file share its text and undo history, and those outlast
/// every pane. The window is never shown.
@MainActor
final class EditorSessionTests: XCTestCase {
    private var source: Source!
    private var window: NSWindow!

    override func setUp() async throws {
        source = Source()
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1000, height: 600),
            styleMask: [.titled], backing: .buffered, defer: true
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Host(source: source))
        settle()
    }

    override func tearDown() async throws {
        window.contentView = nil
        window = nil
        source = nil
    }

    func testTypingInOnePaneShowsInTheOtherAndMovesNothingThere() throws {
        let (first, second) = try twoPanes()
        XCTAssertTrue(first.textStorage === second.textStorage)
        first.scrollRangeToVisible(offset(ofLine: 1000))
        first.setSelectedRange(offset(ofLine: 1000))
        settle()
        let top = try topText(of: first)

        type("new\nlines\n", in: second, at: NSRange(location: 0, length: 0))
        settle()
        XCTAssertTrue(first.string.hasPrefix("new\nlines\nline 1 "))
        XCTAssertEqual(source.text, first.string)
        XCTAssertEqual(try topText(of: first), top)
        XCTAssertEqual(first.selectedRange(), offset(ofLine: 1002))
        XCTAssertEqual(source.session.lineIndex.starts, NativeEditorSelectionEngine.lineStarts(in: first.string as NSString))
    }

    /// AppKit makes every undo in the pane opened first.
    func testUndoMovesTheCaretOfThePaneInUse() throws {
        let (first, second) = try twoPanes()
        let near = offset(ofLine: 3)
        first.setSelectedRange(near)
        type("typed ", in: second, at: offset(ofLine: 900))
        second.setSelectedRange(NSRange(location: 0, length: 0))
        settle()
        let top = try topText(of: first)

        source.session.undoManager.undo()
        settle()
        XCTAssertEqual(first.string, Source.lines)
        XCTAssertEqual(source.text, Source.lines)
        XCTAssertEqual(first.selectedRange(), near)
        XCTAssertEqual(try topText(of: first), top)
        XCTAssertEqual(second.selectedRange(), offset(ofLine: 900))
        XCTAssertTrue(second.visibleRect.contains(try caretPoint(in: second)))

        source.session.undoManager.redo()
        settle()
        XCTAssertEqual(first.selectedRange(), near)
        XCTAssertEqual(second.selectedRange().location, offset(ofLine: 900).location + 6)
    }

    func testAClosedPaneLeavesItsTextAndUndoButNoLayout() throws {
        weak var closed: NativeEditorTextView?
        try autoreleasepool {
            let view = try XCTUnwrap(panes().first)
            type("typed ", in: view, at: NSRange(location: 0, length: 0))
            closed = view
        }
        source.panes = 0
        settle(1)
        XCTAssertNil(closed)
        XCTAssertEqual(source.session.storage.layoutManagers.count, 0)
        XCTAssertTrue(source.session.panes.isEmpty)

        // An agent edits the file while no pane shows it.
        source.text += "\nfrom an agent"
        source.panes = 1
        settle()
        let reopened = try XCTUnwrap(panes().first)
        XCTAssertEqual(reopened.string, "typed " + Source.lines + "\nfrom an agent")
        source.session.undoManager.undo()
        XCTAssertEqual(reopened.string, "typed " + Source.lines)
        source.session.undoManager.undo()
        settle()
        XCTAssertEqual(reopened.string, Source.lines)
        XCTAssertEqual(source.text, Source.lines)
    }

    func testClosingAPaneKeepsWhatWasBeingComposed() throws {
        let view = try XCTUnwrap(panes().first)
        window.makeFirstResponder(view)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(source.text, Source.lines)
        source.panes = 0
        settle()
        XCTAssertEqual(source.text, "か" + Source.lines)
    }

    func testAnOutsideChangeReachesBothPanesAsOneUndoStep() throws {
        let (first, second) = try twoPanes()
        type("typed ", in: first, at: NSRange(location: 0, length: 0))
        settle()
        source.text = "agent\n" + source.text
        settle()
        XCTAssertEqual(first.string, "agent\ntyped " + Source.lines)
        XCTAssertEqual(second.string, first.string)
        source.session.undoManager.undo()
        XCTAssertEqual(second.string, "typed " + Source.lines)
    }

    // MARK: - Support

    @MainActor
    private final class Source: ObservableObject {
        nonisolated static let lines = (1...2000).map { "line \($0) has a few words" }.joined(separator: "\n")
        @Published var text = Source.lines
        @Published var panes = 1
        let session = EditorSession()
    }

    private struct Host: View {
        @ObservedObject var source: Source

        var body: some View {
            HStack(spacing: 0) {
                ForEach(0..<source.panes, id: \.self) { _ in
                    NativeCodeEditorView(
                        text: $source.text,
                        font: .monospacedSystemFont(ofSize: 13, weight: .regular),
                        textColor: .black,
                        backgroundColor: .textBackgroundColor,
                        language: "txt",
                        diagnostics: [],
                        foldRanges: [],
                        foldedLines: [],
                        gutterData: GutterData(),
                        session: source.session
                    )
                }
            }
        }
    }

    private func twoPanes() throws -> (NativeEditorTextView, NativeEditorTextView) {
        source.panes = 2
        settle()
        let first = try XCTUnwrap(source.session.storage.layoutManagers.first?.firstTextView as? NativeEditorTextView)
        let second = try XCTUnwrap(panes().first { $0 !== first })
        return (first, second)
    }

    private func panes() -> [NativeEditorTextView] {
        func find(_ view: NSView) -> [NativeEditorTextView] {
            if let text = view as? NativeEditorTextView { return [text] }
            return view.subviews.flatMap(find)
        }
        return window.contentView.map(find) ?? []
    }

    private func type(_ text: String, in view: NativeEditorTextView, at range: NSRange) {
        window.makeFirstResponder(view)
        view.setSelectedRange(range)
        view.insertText(text, replacementRange: range)
        view.breakUndoCoalescing()
        // The run loop closes the undo group.
        settle(0.1)
    }

    private func offset(ofLine line: Int) -> NSRange {
        NSRange(location: source.session.lineIndex.starts[line - 1], length: 0)
    }

    private func topText(of view: NativeEditorTextView) throws -> String {
        let layoutManager = try XCTUnwrap(view.layoutManager)
        let top = view.visibleRect.minY - view.textContainerInset.height + 1
        let glyph = layoutManager.glyphIndex(for: NSPoint(x: 0, y: top), in: try XCTUnwrap(view.textContainer))
        let text = view.string as NSString
        return text.substring(with: text.lineRange(for: NSRange(location: layoutManager.characterIndexForGlyph(at: glyph), length: 0)))
    }

    private func caretPoint(in view: NativeEditorTextView) throws -> NSPoint {
        let layoutManager = try XCTUnwrap(view.layoutManager)
        let glyphs = layoutManager.glyphRange(
            forCharacterRange: NSRange(location: view.selectedRange().location, length: 1), actualCharacterRange: nil
        )
        let line = layoutManager.boundingRect(forGlyphRange: glyphs, in: try XCTUnwrap(view.textContainer))
        return NSPoint(x: line.midX + view.textContainerOrigin.x, y: line.midY + view.textContainerOrigin.y)
    }

    private func settle(_ seconds: TimeInterval = 0.3) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            autoreleasepool {
                window.contentView?.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
        }
    }
}
