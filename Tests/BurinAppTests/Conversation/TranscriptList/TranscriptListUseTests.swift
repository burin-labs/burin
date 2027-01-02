import AppKit
import SwiftUI
import XCTest
@testable import BurinApp

/// VoiceOver, keys, focus and what a row keeps while it is out of view.
@MainActor
final class TranscriptListUseTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        AccessibilityProbe.enable(for: self)
    }

    override func tearDown() async throws {
        ListPane.setZoom(0)
        try await super.tearDown()
    }

    private func key(_ characters: Int, _ code: UInt16, in pane: ListPane) {
        guard let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: 0,
            windowNumber: pane.window.windowNumber, context: nil,
            characters: String(UnicodeScalar(UInt16(characters))!), charactersIgnoringModifiers: String(UnicodeScalar(UInt16(characters))!),
            isARepeat: false, keyCode: code
        ) else { return XCTFail("no key event") }
        // The window is never shown, so it is not the key window and drops key events.
        pane.window.firstResponder?.keyDown(with: event)
        pane.wait()
    }

    func testVoiceOverReadsEveryRowInOrder() throws {
        let pane = ListPane(ListChat(count: 300))
        let children = pane.scrollView.documentView?.accessibilityChildren() ?? []
        XCTAssertGreaterThanOrEqual(children.count, 300)
        let tops = children.compactMap { (($0 as? NSView)?.accessibilityFrame() ?? ($0 as? NSAccessibilityElement)?.accessibilityFrame())?.maxY }
        XCTAssertEqual(tops.count, children.count)
        XCTAssertEqual(tops, tops.sorted(by: >), "from the top of the chat to its end")

        // Away from the end, to a row that is not drawn.
        let stand = try XCTUnwrap(children[10] as? NSAccessibilityElement)
        let label = try XCTUnwrap(stand.accessibilityLabel())
        XCTAssertFalse(label.isEmpty)
        stand.setAccessibilityFocused(true)
        pane.wait()
        let now = pane.scrollView.documentView?.accessibilityChildren() ?? []
        XCTAssertTrue(now[10] is NSView, "the row itself has taken its place")
        XCTAssertFalse(pane.words().isEmpty)

        // VoiceOver's place is a row; a growing reply must not move it.
        let before = pane.shown()
        let reply = pane.chat.beginReply()
        for chunk in AssistantPaneFixture.chunks(of: AssistantPaneFixture.longReply(), count: 30) {
            pane.chat.stream(chunk, to: reply)
            pane.step()
        }
        XCTAssertEqual(ListPane.shift(before, pane.shown()) ?? .nan, 0, accuracy: 1)
        let host = now[10] as? NSView
        XCTAssertTrue(host === (pane.scrollView.documentView?.accessibilityChildren()?[10] as? NSView), "the same element")
        pane.close()
    }

    func testTheKeysScroll() {
        let pane = ListPane(ListChat(count: 120))
        pane.wait()
        _ = pane.window.makeFirstResponder(pane.scrollView)
        let takesFocus = (pane.window.firstResponder as? NSView)?.isDescendant(of: pane.scrollView) ?? false
        // How far the text should move on screen. A page leaves one line in view.
        let page = pane.scrollView.contentView.bounds.height - 40
        func move(_ name: String, _ character: Int, _ code: UInt16, by expected: CGFloat) {
            let before = pane.shown()
            key(character, code, in: pane)
            XCTAssertEqual(ListPane.shift(before, pane.shown(), expected: expected) ?? .infinity, expected, accuracy: 1, name)
        }
        move("page up", NSPageUpFunctionKey, 116, by: page)
        move("page up", NSPageUpFunctionKey, 116, by: page)
        move("up", NSUpArrowFunctionKey, 126, by: 40)
        move("down", NSDownArrowFunctionKey, 125, by: -40)
        move("page down", NSPageDownFunctionKey, 121, by: -page)
        key(NSHomeFunctionKey, 115, in: pane)
        XCTAssertEqual(pane.offset, 0)
        key(NSEndFunctionKey, 119, in: pane)
        XCTAssertTrue(takesFocus)
        XCTAssertLessThan(abs(pane.distanceFromEnd), 1)
        XCTAssertLessThan(pane.tallestGap(), 40)
        pane.close()
    }

    /// The person types into a row, scrolls away and goes on typing.
    func testTheRowBeingTypedInKeepsTheFocus() throws {
        let chat = ListChat(count: 120)
        chat.fieldRows = [chat.entries[118].id]
        let pane = ListPane(chat)
        let field = try XCTUnwrap(pane.field())
        XCTAssertTrue(pane.window.makeFirstResponder(field))
        let editor = try XCTUnwrap(pane.window.firstResponder as? NSTextView)
        editor.insertText("Half a", replacementRange: editor.selectedRange())
        pane.jump(to: pane.id(5))
        pane.wait()
        let kept = pane.window.firstResponder is NSTextView
        if kept, let editor = pane.window.firstResponder as? NSTextView { editor.insertText(" sentence", replacementRange: editor.selectedRange()) }
        pane.jump(to: pane.id(118))
        pane.wait()
        XCTAssertTrue(kept)
        XCTAssertEqual(pane.field()?.stringValue, "Half a sentence")
        XCTAssertLessThan(pane.overlap(), 1)
        pane.close()
    }

    /// From the message at the top down, and back up to rows that are just out of view.
    func testTabGoesFromRowToRowAndEachIsSeen() {
        let chat = ListChat(count: 120)
        let fields = 59...64
        chat.fieldRows = Set(fields.map { chat.entries[$0].id })
        let pane = ListPane(chat)
        // The rows above are made after those below.
        pane.jump(to: pane.id(66))
        pane.wait()
        pane.jump(to: pane.id(61))
        pane.wait()
        pane.focusField(in: pane.id(61))
        for (index, back) in [62, 63, 64].map({ ($0, false) }) + [63, 62, 61, 60, 59].map({ ($0, true) }) {
            pane.prepare()
            pane.tab(back: back)
            pane.wait()
            XCTAssertEqual(pane.focusedRow()?.id, pane.id(index), "row \(index), \(pane.state())")
            let field = pane.focusedRow()?.field ?? .zero
            XCTAssertTrue(field.minY >= 0 && field.maxY <= pane.scrollView.contentView.bounds.height, "row \(index) at \(field)")
        }
        pane.close()
    }

    func testClickingIntoAFieldHalfInViewMovesNothing() throws {
        let chat = ListChat(count: 120)
        chat.fieldRows = [chat.entries[60].id]
        let pane = ListPane(chat)
        pane.jump(to: pane.id(60))
        pane.wait()
        pane.focusField(in: pane.id(60))
        pane.move(by: (pane.focusedRow()?.field.maxY ?? 0) - 6)
        pane.window.makeFirstResponder(nil)
        pane.wait()
        let before = pane.offset
        let places = try pane.press(at: NSPoint(x: 60, y: 3))
        XCTAssertEqual(pane.focusedRow()?.id, pane.id(60), "the press must reach the field")
        XCTAssertLessThan(pane.focusedRow()?.field.minY ?? 0, 0, "the field must be partly out of view")
        XCTAssertEqual(places.filter { abs($0 - before) > 0.5 }, [], "after the press, after its end, then in between; it was at \(before)")
        pane.close()
    }

    /// An opened row is still open after the reader has been elsewhere, and a
    /// row that holds nothing is let go.
    func testARowKeepsWhatThePersonDidToIt() throws {
        let chat = ListChat(count: 400)
        chat.fieldRows = [chat.entries[200].id]
        let pane = ListPane(chat)
        pane.jump(to: pane.id(200))
        pane.wait()
        let closed = pane.shown()[pane.id(200)]?.height ?? 0
        // As VoiceOver does it: no click and no key reaches the row.
        let button = try XCTUnwrap(AccessibilityProbe.elements("Details", in: pane.scrollView).first)
        XCTAssertTrue(button.accessibilityPerformPress())
        pane.wait()
        let opened = pane.shown()[pane.id(200)]?.height ?? 0
        XCTAssertGreaterThan(opened, closed + 50)
        var mostRows = 0
        for _ in 0..<60 {
            pane.move(by: -560)
            mostRows = max(mostRows, pane.rowViews())
        }
        XCTAssertLessThan(mostRows, 40)
        XCTAssertLessThan(pane.scrollView.hostCount, 40)
        pane.jump(to: pane.id(200))
        pane.wait()
        XCTAssertEqual(pane.shown()[pane.id(200)]?.height ?? 0, opened, accuracy: 1)
        pane.close()
    }

    /// A reply that grew, and a row that got another width, hold nothing the person did.
    func testRowsThatOnlyGrewAreLetGo() {
        let pane = ListPane(ListChat(count: 10))
        for _ in 0..<100 {
            let reply = pane.chat.beginReply()
            for chunk in AssistantPaneFixture.chunks(of: String(AssistantPaneFixture.longReply().prefix(600)), count: 5) {
                pane.chat.stream(chunk, to: reply)
                pane.step()
            }
            pane.chat.finish(reply)
            pane.step()
        }
        XCTAssertEqual(pane.chat.entries.count, 110)
        XCTAssertLessThan(pane.scrollView.hostCount, 20)
        for width in [300, 700, 420] { pane.resize(to: CGFloat(width)) }
        pane.jump(to: pane.id(0))
        pane.wait()
        XCTAssertLessThan(pane.scrollView.hostCount, 20, "after three widths")
        pane.close()
    }

    func testARowThatNeverSettlesDoesNotKeepTheListBusy() {
        let chat = ListChat(count: 120)
        chat.restlessRow = chat.entries[118].id
        let pane = ListPane(chat)
        let asked = RestlessRow.questions
        XCTAssertGreaterThan(asked, 0, "the row must be drawn")
        for _ in 0..<50 { pane.step() }
        XCTAssertLessThan(RestlessRow.questions - asked, 10)
        pane.jump(to: pane.id(40))
        pane.wait()
        XCTAssertNotNil(pane.shown()[pane.id(40)], pane.state())
        pane.scrollView.follow()
        pane.wait()
        XCTAssertLessThan(abs(pane.distanceFromEnd), 1)
        pane.close()
    }

    /// The list of every row, which VoiceOver shows without drawing them.
    func testTheTimelineReachesRowsFarAway() throws {
        let pane = ListPane(ListChat(count: 300))
        let rotor = try XCTUnwrap(pane.scrollView.documentView?.accessibilityCustomRotors().first)
        let search = try XCTUnwrap(rotor.itemSearchDelegate)
        let parameters = NSAccessibilityCustomRotor.SearchParameters()
        parameters.searchDirection = .next
        parameters.filterString = "Row 40:"
        let offset = pane.offset
        let item = try XCTUnwrap(search.rotor(rotor, resultFor: parameters))
        XCTAssertEqual(item.customLabel, "User message: Row 40: why does the parser fail on empty input?")
        XCTAssertEqual(pane.offset, offset, "looking for a row must not move the reader")
        let token = try XCTUnwrap(item.itemLoadingToken)
        XCTAssertNotNil(rotor.itemLoadingDelegate?.accessibilityElement(withToken: token))
        pane.wait()
        XCTAssertNotNil(pane.shown()[pane.id(40)], pane.state())
        parameters.currentItem = item
        parameters.searchDirection = .previous
        parameters.filterString = "user message"
        XCTAssertEqual(search.rotor(rotor, resultFor: parameters)?.customLabel, "User message: Row 34: why does the parser fail on empty input?")
        pane.close()
    }

    func testResizingAndZoomingWhileALongReplyGrows() {
        for reading in [false, true] {
            let pane = ListPane(ListChat(count: 60))
            let reply = pane.chat.beginReply()
            let chunks = AssistantPaneFixture.chunks(of: AssistantPaneFixture.longReply(), count: 80)
            var away: [String: CGRect] = [:]
            for (number, chunk) in chunks.enumerated() {
                pane.chat.stream(chunk, to: reply)
                if number == 20, reading {
                    pane.jump(to: pane.id(41))
                    pane.wait()
                    away = pane.shown()
                }
                if number > 20, number % 10 == 0 { pane.resize(to: [300, 700, 420][number / 10 % 3]) }
                if number == 35 || number == 55 {
                    ListPane.setZoom(number == 35 ? 6 : 0)
                }
                pane.step()
                if reading, number > 20 {
                    XCTAssertEqual(pane.shown()[pane.id(41)]?.minY ?? .nan, away[pane.id(41)]?.minY ?? 0, accuracy: 1.5, "chunk \(number): \(pane.state())")
                } else if !reading {
                    XCTAssertLessThan(abs(pane.distanceFromEnd), 1, "chunk \(number): \(pane.state())")
                }
                XCTAssertLessThan(pane.tallestGap(), 40, "chunk \(number): \(pane.state())")
            }
            pane.close()
        }
    }

}
