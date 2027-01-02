import AcceptanceSupport
import AppKit
import LSPClient
import XCTest
@testable import BurinApp

/// The box beside the pointer while a program is paused. Its window is outside
/// every screen.
@MainActor
final class HoverValueTests: XCTestCase {
    private var window: NSWindow!
    private var textView: NSTextView!
    private var hover: HoverEvalController!
    private var answer: CheckedContinuation<String?, Never>?
    private var before: (Bool, [String: [DAPVariable]])!

    override func setUp() async throws {
        let debugger = DebugManager.shared
        before = (debugger.isPaused, debugger.variables)
        textView = NSTextView(usingTextLayoutManager: false)
        textView.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        textView.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        textView.string = "let apples = 7\nlet pears = apples \nlet plums = 1"
        window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 600, height: 400),
                          styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = textView
        hover = HoverEvalController(textView: textView) { [weak self] _ in
            await withCheckedContinuation { self?.answer = $0 }
        }
        debugger.isPaused = true
    }

    override func tearDown() async throws {
        answer?.resume(returning: nil)
        answer = nil
        HoverTooltipWindow.dismiss()
        (DebugManager.shared.isPaused, DebugManager.shared.variables) = before
        hover = nil
        window.close()
    }

    func testAShortValueGetsASmallBoxThatLeavesItsLineInView() throws {
        let box = try show("5")
        XCTAssertLessThan(box.frame.width, 130)
        XCTAssertLessThan(box.frame.height, 60)
        let line = onScreen(try line(of: "pears"))
        XCTAssertFalse(box.frame.insetBy(dx: 0, dy: 0.5).intersects(line), "\(box.frame) covers \(line)")
    }

    func testALongValueScrollsInABoxOfLimitedSize() throws {
        let box = try show(String(repeating: "many words and ", count: 400))
        XCTAssertLessThanOrEqual(box.frame.width, 390)
        XCTAssertEqual(box.frame.height, 234)
        let scroll = try XCTUnwrap(box.contentView?.subviews.first as? NSScrollView)
        XCTAssertGreaterThan(try XCTUnwrap(scroll.documentView).frame.height, scroll.contentSize.height * 2)
    }

    func testAStructureIsShownWholeWhileItFits() throws {
        let small = try show("5").frame.height
        let box = try show("{\n  name: \"pears\",\n  sizes: [\n    1,\n    2\n  ]\n}")
        XCTAssertGreaterThan(box.frame.height, small * 2)
        XCTAssertLessThan(box.frame.height, 234)
        let scroll = try XCTUnwrap(box.contentView?.subviews.first as? NSScrollView)
        XCTAssertLessThanOrEqual(try XCTUnwrap(scroll.documentView).frame.height, scroll.contentSize.height)
    }

    func testTheBoxGrowsWithTheEditorsText() throws {
        let small = try show("5").frame.size
        textView.font = .monospacedSystemFont(ofSize: 26, weight: .regular)
        let large = try show("5").frame.size
        XCTAssertGreaterThan(large.width, small.width * 1.5)
        XCTAssertGreaterThan(large.height, small.height * 1.4)
    }

    func testWithoutAValueTheTypeShows() throws {
        try ask(about: "pears")
        reply("Cannot evaluate pears")
        XCTAssertNil(HoverTooltipWindow.current)
        showType()
        XCTAssertEqual(HoverTooltipWindow.current?.showsValue, false)
    }

    func testTheValueReplacesATypeThatCameFirst() throws {
        try ask(about: "pears")
        showType()
        reply("5")
        XCTAssertEqual(HoverTooltipWindow.current?.showsValue, true)
    }

    func testATypeThatComesSecondLeavesTheValue() throws {
        let box = try show("5")
        showType()
        XCTAssertTrue(HoverTooltipWindow.current === box)
    }

    func testATypeInAnotherWindowReplacesTheValue() throws {
        _ = try show("5")
        let other = NSWindow(contentRect: window.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        other.isReleasedWhenClosed = false
        defer { other.close() }
        showType(in: other)
        XCTAssertEqual(HoverTooltipWindow.current?.showsValue, false)
    }

    func testTypingClosesTheValueAndDropsALateOne() throws {
        let box = try show("5")
        let storage = try XCTUnwrap(textView.textStorage)
        storage.addAttribute(.foregroundColor, value: NSColor.red, range: NSRange(location: 0, length: 3))
        XCTAssertTrue(HoverTooltipWindow.current === box, "colouring the text closed the value")
        textView.insertText("x", replacementRange: NSRange(location: 20, length: 0))
        XCTAssertNil(HoverTooltipWindow.current)

        try ask(about: "apples")
        textView.insertText("x", replacementRange: NSRange(location: 20, length: 0))
        reply("5")
        XCTAssertNil(HoverTooltipWindow.current, "the answer was about the word before it changed")
    }

    /// The space at the end of line 2 belongs to no word, nor does the rest of
    /// the line, where the value of the last word once stayed.
    func testTheValueClosesBesideItsWord() throws {
        for offset in [CGFloat(4), 60] {
            _ = try show("5", of: "apples", line: 1)
            let word = try rect(of: "apples", line: 1)
            hover.pointerMoved(to: NSPoint(x: word.maxX + offset, y: word.midY))
            XCTAssertNil(HoverTooltipWindow.current, "\(offset) points past the word")
        }
    }

    func testTheValueClosesWhenTheProgramMovesOn() throws {
        _ = try show("5")
        DebugManager.shared.isPaused = true
        XCTAssertNil(HoverTooltipWindow.current)
    }

    // MARK: - Steps

    private func show(_ value: String, of word: String = "pears", line: Int = 1) throws -> HoverTooltipWindow {
        hover.pointerMoved(to: NSPoint(x: 599, y: 399))
        try ask(about: word, line: line)
        reply(value)
        let box = try XCTUnwrap(HoverTooltipWindow.current)
        XCTAssertTrue(box.showsValue)
        return box
    }

    private func ask(about word: String, line: Int = 1) throws {
        let word = try rect(of: word, line: line)
        hover.pointerMoved(to: NSPoint(x: word.midX, y: word.midY))
        TestWait.until("the question about the word") { answer != nil }
    }

    private func reply(_ value: String) {
        answer?.resume(returning: value)
        answer = nil
        for _ in 0..<20 { TestWait.oneTurn() }
    }

    private func showType(in other: NSWindow? = nil) {
        let window = other ?? self.window!
        HoverTooltipWindow.show(markdown: "```harn\nlet pears: int\n```", at: window.frame.origin, in: window)
    }

    private func rect(of word: String, line: Int) throws -> NSRect {
        let text = textView.string as NSString
        let lines = text.components(separatedBy: "\n")
        let start = lines[..<line].reduce(0) { $0 + ($1 as NSString).length + 1 }
        let range = text.range(of: word, range: NSRange(location: start, length: text.length - start))
        let layout = try XCTUnwrap(textView.layoutManager)
        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let origin = textView.textContainerOrigin
        return layout.boundingRect(forGlyphRange: glyphs, in: try XCTUnwrap(textView.textContainer))
            .offsetBy(dx: origin.x, dy: origin.y)
    }

    private func line(of word: String) throws -> NSRect {
        var line = try rect(of: word, line: 1)
        (line.origin.x, line.size.width) = (0, 600)
        return line
    }

    private func onScreen(_ rect: NSRect) -> NSRect {
        window.convertToScreen(textView.convert(rect, to: nil))
    }
}
