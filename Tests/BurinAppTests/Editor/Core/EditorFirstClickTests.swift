import AcceptanceSupport
import AppKit
import SwiftUI
import XCTest
@testable import BurinApp

/// The caret of a file that was just opened, before and after its first click,
/// and text an input method is composing there.
/// The window is never shown; it only gives the text view a responder chain.
@MainActor
final class EditorFirstClickTests: XCTestCase {
    private var window: NSWindow!
    private var textView: NativeEditorTextView!
    private var hosting: NSHostingView<NativeCodeEditorView>!

    override func setUp() async throws {
        let content = (1...20).map { "line \($0)" }.joined(separator: "\n")
        hosting = NSHostingView(rootView: NativeCodeEditorView(
            text: .constant(content),
            font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            textColor: .labelColor,
            backgroundColor: .textBackgroundColor,
            language: "txt",
            diagnostics: [],
            foldRanges: [],
            foldedLines: [],
            gutterData: GutterData()
        ))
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
        hosting = nil
    }

    func testNewlyOpenedFileStartsWithTheCaretAtTheTop() {
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 0, length: 0))
    }

    func testFirstClickFocusesAndPlacesTheCaret() throws {
        let target = (textView.string as NSString).range(of: "line 5").location + 3
        window.makeFirstResponder(nil)

        // What NSWindow does with a click on an unfocused text view.
        XCTAssertTrue(window.makeFirstResponder(textView))
        let point = try locationInWindow(ofCharacter: target)
        NSApplication.shared.postEvent(try mouseEvent(.leftMouseUp, at: point), atStart: false)
        textView.mouseDown(with: try mouseEvent(.leftMouseDown, at: point))
        settle()
        TestWait.until("the caret where the click was", lastSeen: "\(textView.selectedRange())") {
            textView.selectedRange() == NSRange(location: target, length: 0)
        }

        XCTAssertTrue(window.firstResponder === textView)
        XCTAssertEqual(textView.selectedRange(), NSRange(location: target, length: 0))
    }

    /// The document has composed characters only once they are committed, so the
    /// editor once took any redraw for a change that removed them.
    func testARedrawLeavesTextBeingComposedAlone() {
        window.makeFirstResponder(textView)
        let before = textView.string
        textView.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
        hosting.rootView.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        settle()
        XCTAssertEqual(textView.font?.pointSize, 14, "the editor was not redrawn")
        XCTAssertTrue(textView.hasMarkedText())
        XCTAssertEqual(textView.string, "にほ" + before)
    }

    private func locationInWindow(ofCharacter index: Int) throws -> NSPoint {
        let layoutManager = try XCTUnwrap(textView.layoutManager)
        let container = try XCTUnwrap(textView.textContainer)
        // Layout is lazy; positions are estimates until everything above is laid out.
        layoutManager.ensureLayout(for: container)
        let glyphs = layoutManager.glyphRange(forCharacterRange: NSRange(location: index, length: 1), actualCharacterRange: nil)
        let rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: container)
        let origin = textView.textContainerOrigin
        return textView.convert(NSPoint(x: rect.minX + origin.x + 1, y: rect.midY + origin.y), to: nil)
    }

    private func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
    }

    /// Lets the work the editor deferred to later run-loop turns finish.
    private func settle() {
        TestWait.steady("the caret and the text's size", turns: 30) {
            [NSRect(x: textView.selectedRange().location, y: textView.selectedRange().length, width: 0, height: 0), textView.frame]
        }
    }

    private static func findTextView(in view: NSView) -> NativeEditorTextView? {
        if let match = view as? NativeEditorTextView { return match }
        return view.subviews.lazy.compactMap { findTextView(in: $0) }.first
    }
}
