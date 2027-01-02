import AppKit
import SwiftUI
import XCTest
@testable import BurinApp

/// Which lines stay on screen when the editor is resized or typed into.
/// The window is never shown; it only gives the views a place to live.
@MainActor
final class EditorViewportTests: XCTestCase {
    private var window: NSWindow!
    private var textView: NativeEditorTextView!
    private var source: Source!

    override func setUp() async throws {
        source = Source()
        let hosting = NSHostingView(rootView: Host(source: source))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                          styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        textView = try XCTUnwrap(Self.findTextView(in: hosting))
        settle()
    }

    override func tearDown() async throws {
        window.close()
        window = nil
        textView = nil
        source = nil
    }

    /// With its own version of this method a text view gets AppKit's old caret,
    /// which draws the text below it again on every blink.
    func testTheSystemDrawsTheCaret() {
        let draw = #selector(NSTextView.drawInsertionPoint(in:color:turnedOn:))
        XCTAssertEqual(NativeEditorTextView.instanceMethod(for: draw), NSTextView.instanceMethod(for: draw))
    }

    func testResizingKeepsTheReadersPlaceWhenTheCaretIsElsewhere() throws {
        let scrollView = try XCTUnwrap(textView.enclosingScrollView)
        textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
        settle()
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 2000))
        settle()
        let topLine = try firstVisibleCharacter()
        XCTAssertGreaterThan(topLine, 0)

        // Narrow enough to wrap every line above, which moves them all down.
        for width in [500, 300, 280] {
            window.setContentSize(NSSize(width: width, height: 400))
            settle()
            XCTAssertEqual(try firstVisibleCharacter(), topLine, "at width \(width)")
        }
        XCTAssertGreaterThan(scrollView.contentView.bounds.origin.y, 2000, "the lines never wrapped")
    }

    /// Wider line numbers leave the text less room, so zooming wraps it again.
    func testZoomScalesTheLineNumbersAndKeepsTheReadersPlace() throws {
        let gutter = try XCTUnwrap(textView.superview?.subviews.lazy.compactMap { $0 as? GutterView }.first)
        try XCTUnwrap(textView.enclosingScrollView).contentView.scroll(to: NSPoint(x: 0, y: 9000))
        settle()
        let topLine = try lineNumber(at: firstVisibleCharacter())
        let clipView = try XCTUnwrap(textView.enclosingScrollView).contentView
        let normalWidth = gutter.frame.width
        for (factor, width) in [(0.8, 600), (1.4, 500), (1.6, 700), (1, 600)] {
            source.fontSize = 13 * factor
            window.setContentSize(NSSize(width: width, height: 400))
            settle()
            XCTAssertEqual(gutter.regularLineNumberFont.pointSize, 10 * factor, accuracy: 0.01)
            XCTAssertEqual(gutter.frame.width, normalWidth * factor, accuracy: 1.5)
            XCTAssertEqual(textView.frame.minX, gutter.frame.maxX)
            XCTAssertEqual(textView.frame.maxX, clipView.bounds.width, "The text wraps at an old width.")
            XCTAssertEqual(try lineNumber(at: firstVisibleCharacter()), topLine, "at \(factor)")
        }
    }

    /// The column gets wider with the line that needs one more digit.
    func testLineNumbersStayWholeAndClearOfTheMarks() throws {
        let gutter = try XCTUnwrap(textView.superview?.subviews.lazy.compactMap { $0 as? GutterView }.first)
        var width: CGFloat = 62
        for lines in [999, 9_999] {
            source.text = (1...lines).map { "line \($0)" }.joined(separator: "\n")
            settle()
            XCTAssertEqual(gutter.frame.width, width, "\(lines) lines")
            textView.setSelectedRange(NSRange(location: textView.string.utf16.count, length: 0))
            textView.insertText("\nx", replacementRange: NSRange(location: NSNotFound, length: 0))
            settle()
            textView.scrollRangeToVisible(textView.selectedRange())
            settle()

            XCTAssertGreaterThan(gutter.frame.width, width)
            XCTAssertEqual(textView.frame.minX, gutter.frame.maxX)
            XCTAssertEqual(textView.frame.maxX, try XCTUnwrap(textView.enclosingScrollView).contentView.bounds.width)
            width = gutter.frame.width

            let plain = try picture(of: gutter)
            let empty = plain.colorAt(x: 0, y: 0)
            let numbers = columns(of: plain) { color, _, _ in color != empty }
            gutter.diagnosticMarks = Dictionary(uniqueKeysWithValues: (0...lines).map {
                ($0, DiagnosticGutterMark(id: $0, severity: .error, count: 1, messages: []))
            })
            let marked = try picture(of: gutter)
            gutter.diagnosticMarks = [:]
            let marks = columns(of: marked) { $0 != plain.colorAt(x: $1, y: $2) }
            XCTAssertLessThan(try XCTUnwrap(marks.last), try XCTUnwrap(numbers.first), "a mark covers a number of \(lines + 1) lines")
        }
    }

    private func picture(of gutter: GutterView) throws -> NSBitmapImageRep {
        let image = try XCTUnwrap(gutter.bitmapImageRepForCachingDisplay(in: gutter.visibleRect))
        gutter.cacheDisplay(in: gutter.visibleRect, to: image)
        return image
    }

    /// The pixel columns where a pixel passes `test`, which gets its color and place.
    private func columns(of image: NSBitmapImageRep, where test: (NSColor?, Int, Int) -> Bool) -> [Int] {
        (0..<image.pixelsWide).filter { x in (0..<image.pixelsHigh).contains { test(image.colorAt(x: x, y: $0), x, $0) } }
    }

    /// An agent or another program rewrites the open file. The new text has no
    /// layout yet, and the line held during the first layout is long out of date.
    func testReloadingTheFileKeepsTheReadersPlace() throws {
        let scrollView = try XCTUnwrap(textView.enclosingScrollView)
        let topLine = { try self.lineNumber(at: self.firstVisibleCharacter()) }
        for (position, addition) in [(9000.0, "one"), (3000.0, "two")] {
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: position))
            settle()
            let before = try topLine()
            source.text += "\n" + addition
            settle()
            XCTAssertTrue(textView.string.hasSuffix(addition), "the editor never took the new text")
            XCTAssertEqual(try topLine(), before, "at \(position)")
        }
    }

    func testChangingTheThemeRecolorsTheCurrentLineNumber() throws {
        let gutter = try XCTUnwrap(textView.superview?.subviews.lazy.compactMap { $0 as? GutterView }.first)
        XCTAssertEqual(gutter.currentLineColor, .black)
        source.textColor = .white
        settle()
        XCTAssertEqual(gutter.currentLineColor, .white)
    }

    /// TextKit guesses the height of text it has not laid out, far too low.
    func testANewlyOpenedFileScrollsToItsLastLine() throws {
        let documentView = try XCTUnwrap(textView.superview)
        let layoutManager = try XCTUnwrap(textView.layoutManager)
        layoutManager.ensureLayout(for: try XCTUnwrap(textView.textContainer))
        let last = layoutManager.lineFragmentRect(forGlyphAt: layoutManager.numberOfGlyphs - 1, effectiveRange: nil)
        XCTAssertGreaterThanOrEqual(documentView.frame.height, last.maxY)
        XCTAssertLessThan(documentView.frame.height, last.maxY + 100)
    }

    func testTypingLinesAtTheEndKeepsTheCaretOnScreen() throws {
        textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
        textView.scrollRangeToVisible(textView.selectedRange())
        for _ in 0..<40 {
            textView.insertText("\nx", replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        settle()

        let layoutManager = try XCTUnwrap(textView.layoutManager)
        let last = NSRange(location: (textView.string as NSString).length - 1, length: 1)
        let caretLine = layoutManager.boundingRect(
            forGlyphRange: layoutManager.glyphRange(forCharacterRange: last, actualCharacterRange: nil),
            in: try XCTUnwrap(textView.textContainer)
        ).offsetBy(dx: 0, dy: textView.textContainerOrigin.y)
        XCTAssertTrue(textView.visibleRect.contains(NSPoint(x: textView.visibleRect.midX, y: caretLine.midY)))
    }

    private final class Source: ObservableObject {
        @Published var textColor = NSColor.black
        @Published var fontSize: CGFloat = 13
        @Published var text = (1...4000).map { "line \($0) with enough words after it to wrap once" }.joined(separator: "\n")
    }

    private struct Host: View {
        @ObservedObject var source: Source

        var body: some View {
            NativeCodeEditorView(
                text: $source.text,
                font: .monospacedSystemFont(ofSize: source.fontSize, weight: .regular),
                textColor: source.textColor,
                backgroundColor: .textBackgroundColor,
                language: "txt",
                diagnostics: [],
                foldRanges: [],
                foldedLines: [],
                gutterData: GutterData()
            )
        }
    }

    private func lineNumber(at character: Int) -> Int {
        (textView.string as NSString).substring(to: character).filter { $0 == "\n" }.count + 1
    }

    private func firstVisibleCharacter() throws -> Int {
        let layoutManager = try XCTUnwrap(textView.layoutManager)
        let top = textView.visibleRect.minY - textView.textContainerInset.height + 1
        let glyph = layoutManager.glyphIndex(for: NSPoint(x: 0, y: top), in: try XCTUnwrap(textView.textContainer))
        return layoutManager.characterIndexForGlyph(at: glyph)
    }

    private func settle() {
        for _ in 0..<5 {
            window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }

    private static func findTextView(in view: NSView) -> NativeEditorTextView? {
        if let textView = view as? NativeEditorTextView { return textView }
        return view.subviews.lazy.compactMap(findTextView(in:)).first
    }
}
