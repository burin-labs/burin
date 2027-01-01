#if DEBUG // uses hooks that release builds leave out
import AcceptanceSupport
import SwiftUI
import XCTest
import BurinCore
@testable import BurinApp
import LSPClient

/// Covers the row list, following edits and the caret, and that only rows on screen are built.
@MainActor
final class DocumentOutlineViewTests: XCTestCase {
    private func symbol(_ name: String, _ lines: ClosedRange<Int>, _ children: [LSPDocumentSymbol] = []) -> LSPDocumentSymbol {
        let range = LSPRange(
            start: LSPPosition(line: lines.lowerBound, character: 0),
            end: LSPPosition(line: lines.upperBound, character: 1)
        )
        return LSPDocumentSymbol(name: name, detail: nil, kind: 12, range: range, selectionRange: range, children: children)
    }

    /// An outline showing `/outline.ts`, whose symbols are whatever `answer` holds when it is asked.
    private var answer: [LSPDocumentSymbol] = []
    private var asked = 0

    private func outline(_ symbols: [LSPDocumentSymbol], emptyRetryInterval: Duration = .seconds(60)) -> DocumentOutline {
        answer = symbols
        let outline = DocumentOutline(openingDelay: .zero, emptyRetryInterval: emptyRetryInterval) { [self] _ in
            asked += 1
            return answer
        }
        outline.listAppeared()
        outline.show("/outline.ts")
        wait { !outline.rows.isEmpty || symbols.isEmpty && asked > 0 }
        return outline
    }

    private func wait(for what: String = "the outline's answer", until isDone: () -> Bool) {
        TestWait.until(what, isDone)
        // An answer is built off the main thread after it arrives.
        TestWait.steady("the requests") { asked }
    }

    private func id(_ name: String, in outline: DocumentOutline) throws -> Int {
        try XCTUnwrap(outline.rows.first { $0.name == name }?.id, name)
    }

    private func jumpLine(_ name: String, in outline: DocumentOutline) throws -> Int? {
        let line = MutexBox<Int?>(initialState: nil)
        let token = NotificationCenter.default.addObserver(forName: .editorScrollToLine, object: nil, queue: nil) {
            let sent = $0.userInfo?["line"] as? Int
            line.withLock { $0 = sent }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        outline.jump(to: try id(name, in: outline))
        return line.withLock { $0 }
    }

    // MARK: - Rows

    func testRowsFollowTheDocumentAndLeaveOutTheChildrenOfClosedSymbols() throws {
        let inner = symbol("Inner", 2...6, [symbol("deep", 3...4)])
        let outline = outline([symbol("Outer", 0...10, [inner, symbol("last", 7...8)]), symbol("after", 12...14)])
        XCTAssertEqual(outline.rows.map(\.name), ["Outer", "Inner", "deep", "last", "after"])
        XCTAssertEqual(outline.rows.map(\.depth), [0, 1, 2, 1, 0])
        XCTAssertEqual(outline.rows.map(\.hasChildren), [true, true, false, false, false])

        outline.toggle(try id("Inner", in: outline))
        XCTAssertEqual(outline.rows.map(\.name), ["Outer", "Inner", "last", "after"])
        XCTAssertEqual(outline.rows.map(\.isExpanded), [true, false, true, true])
    }

    func testSymbolsReportedTwiceKeepSeparateRows() {
        XCTAssertEqual(Set(outline([symbol("same", 1...2), symbol("same", 1...2)]).rows.map(\.id)).count, 2)
    }

    // MARK: - The caret

    func testTheCaretHighlightsItsSymbolsAndNamesTheSmallest() throws {
        let inner = symbol("Inner", 2...6, [symbol("deep", 3...4)])
        let outline = outline([symbol("Outer", 0...10, [inner]), symbol("after", 12...14)])
        func highlighted() -> [String] { outline.rows.filter { outline.highlight(for: $0.id).isActive }.map(\.name) }

        outline.moveCaret(toLine: 5)
        XCTAssertEqual(outline.currentRow, try id("deep", in: outline))
        XCTAssertEqual(highlighted(), ["Outer", "Inner", "deep"])
        XCTAssertEqual(outline.scope?.name, "deep")

        outline.toggle(try id("Inner", in: outline))
        XCTAssertEqual(outline.currentRow, try id("Inner", in: outline), "a hidden row cannot be the current one")
        XCTAssertEqual(outline.scope?.name, "deep", "the breadcrumb still names it")

        outline.moveCaret(toLine: 11)
        XCTAssertEqual(highlighted(), ["Outer"])
        outline.moveCaret(toLine: 21)
        XCTAssertNil(outline.currentRow)
        XCTAssertNil(outline.scope)
    }

    // MARK: - Edits

    func testAnAddedLineMovesTheSymbolsBelowItUntilTheNextAnswer() throws {
        let outline = outline([symbol("above", 0...2), symbol("around", 4...8, [symbol("inside", 7...8)]), symbol("below", 10...12)])
        outline.textChanged(in: "/outline.ts", editedLine: 5, lineDelta: 3)
        XCTAssertEqual(try ["above", "around", "inside", "below"].map { try jumpLine($0, in: outline) }, [1, 5, 11, 14])
        outline.moveCaret(toLine: 12)
        XCTAssertEqual(outline.currentRow, try id("inside", in: outline))

        outline.textChanged(in: "/outline.ts", editedLine: 5, lineDelta: -3)
        XCTAssertEqual(try ["above", "around", "inside", "below"].map { try jumpLine($0, in: outline) }, [1, 5, 8, 11])
    }

    func testANewAnswerKeepsWhatWasCollapsedAndWhichRowIsWhich() throws {
        let methods = [symbol("a", 1...2), symbol("b", 3...4)]
        let outline = outline([symbol("Class", 0...5, methods), symbol("tail", 7...8, [symbol("t", 8...8)])])
        outline.toggle(try id("tail", in: outline))
        let before = try id("b", in: outline)

        outline.textChanged(in: "/outline.ts", editedLine: nil, lineDelta: nil)
        answer = [symbol("New", 0...1), symbol("Class", 2...7, [symbol("a", 3...4), symbol("b", 5...6)]),
                  symbol("tail", 9...10, [symbol("t", 10...10)])]
        outline.textSettled(in: "/outline.ts")
        wait { outline.rows.first?.name == "New" }

        XCTAssertEqual(outline.rows.map(\.name), ["New", "Class", "a", "b", "tail"])
        XCTAssertEqual(try id("b", in: outline), before)
        XCTAssertEqual(try jumpLine("b", in: outline), 6)
    }

    func testAnAnswerAboutOlderTextIsDropped() {
        var reply: CheckedContinuation<[LSPDocumentSymbol], Never>?
        let outline = DocumentOutline(openingDelay: .zero) { _ in await withCheckedContinuation { reply = $0 } }
        outline.listAppeared()
        outline.show("/outline.ts")
        wait { reply != nil }
        outline.textChanged(in: "/outline.ts", editedLine: 0, lineDelta: 1)
        reply?.resume(returning: [symbol("stale", 0...1)])
        reply = nil
        TestWait.steady("the rows", turns: 30) { outline.rows }
        XCTAssertEqual(outline.rows, [])

        outline.textSettled(in: "/outline.ts")
        wait { reply != nil }
        reply?.resume(returning: [symbol("fresh", 1...2)])
        wait { !outline.rows.isEmpty }
        XCTAssertEqual(outline.rows.map(\.name), ["fresh"])
    }

    func testAnEmptyAnswerIsAskedForAgainWhenTheCaretMovesLater() {
        let patient = outline([])
        patient.moveCaret(toLine: 2)
        TestWait.steady("the requests", turns: 30) { asked }
        XCTAssertEqual(asked, 1)

        asked = 0
        let eager = outline([], emptyRetryInterval: .zero)
        answer = [symbol("late", 0...1)]
        eager.moveCaret(toLine: 2)
        wait { !eager.rows.isEmpty }
        XCTAssertEqual(eager.rows.map(\.name), ["late"])
    }

    func testAnEmptyAnswerIsAskedForAgainOnItsOwnButNotForEver() {
        // The fourth question is answered, however slowly this test is run.
        let loading = DocumentOutline(openingDelay: .zero, emptyRetryInterval: .milliseconds(10)) { [self] _ in
            asked += 1
            return asked > 3 ? [symbol("late", 0...1)] : []
        }
        loading.listAppeared()
        loading.show("/outline.ts")
        wait { !loading.rows.isEmpty }
        XCTAssertEqual(loading.rows.map(\.name), ["late"])
        XCTAssertEqual(asked, 4, "an answer ends the questions")

        asked = 0
        let plain = outline([], emptyRetryInterval: .milliseconds(1))
        wait(for: "the last question") { asked == 7 }
        TestWait.steady("the requests", turns: 50) { asked }
        XCTAssertEqual(asked, 7)
        XCTAssertEqual(plain.rows, [])
    }

    func testGoingBackToAFileShowsItsOutlineAsItWasLeft() throws {
        let outline = outline([symbol("Class", 0...5, [symbol("a", 1...2)])])
        outline.toggle(try id("Class", in: outline))
        answer = [symbol("other", 0...1)]
        outline.show("/other.ts")
        XCTAssertEqual(outline.rows, [], "another file's symbols must not stay on screen")
        wait { !outline.rows.isEmpty }

        outline.show("/outline.ts")
        XCTAssertEqual(outline.rows.map(\.name), ["Class"])
        XCTAssertEqual(outline.rows.map(\.isExpanded), [false])

        outline.show("/other.ts")
        outline.textChanged(in: "/outline.ts", editedLine: 0, lineDelta: 1)
        outline.show("/outline.ts")
        XCTAssertEqual(outline.rows, [], "it was edited while another file was shown")
    }

    // MARK: - Cost

    #if DEBUG
    func testNestedOutlineBuildsOnlyTheRowsOnScreen() {
        let methods = (0..<1000).map { symbol("method\($0)", ($0 * 3 + 1)...($0 * 3 + 2)) }
        let outline = outline([symbol("Big", 0...3002, methods)])
        OutlineSymbolRow.bodyEvaluations = 0
        let window = mount(outline)
        defer { window.contentView = nil }
        XCTAssertGreaterThan(OutlineSymbolRow.bodyEvaluations, 5, "The outline never drew its rows")
        XCTAssertLessThan(OutlineSymbolRow.bodyEvaluations, 100)
    }

    /// The size of a 100,000-line C file.
    func testTypingRedrawsNoRowsAndALineMovesOnlyNumbers() throws {
        let functions = (0..<6250).map { symbol("function\($0)", ($0 * 16)...($0 * 16 + 12)) }
        let outline = outline(functions)
        let window = mount(outline)
        defer { window.contentView = nil }
        outline.moveCaret(toLine: 5)
        settle(window)

        func rowsRedrawn(_ change: () -> Void) -> Int {
            OutlineSymbolRow.bodyEvaluations = 0
            change()
            settle(window)
            return OutlineSymbolRow.bodyEvaluations
        }
        var line = 5
        let sameLine = rowsRedrawn {
            outline.textChanged(in: "/outline.ts", editedLine: line - 1, lineDelta: 0)
            outline.moveCaret(toLine: line)
        }
        let newLine = rowsRedrawn {
            outline.textChanged(in: "/outline.ts", editedLine: line - 1, lineDelta: 1)
            line += 1
            outline.moveCaret(toLine: line)
        }
        let requests = asked
        answer = (0..<6250).map { symbol("function\($0)", ($0 == 0 ? 0 : $0 * 16 + 9)...($0 * 16 + 21)) }
        let answered = rowsRedrawn {
            outline.textSettled(in: "/outline.ts")
            wait { asked > requests }
        }
        XCTAssertEqual(sameLine, 0)
        XCTAssertEqual(newLine, 0)
        XCTAssertEqual(answered, 0, "only lines changed")
        XCTAssertEqual(try jumpLine("function1", in: outline), 26)

        let entered = rowsRedrawn { outline.moveCaret(toLine: 27) }
        XCTAssertEqual(entered, 2, "the row the caret left and the one it entered")
    }
    #endif

    // MARK: - The person's place

    func testAnUpdateKeepsTheScrollPositionAndTheHighlight() throws {
        func functions(from line: Int) -> [LSPDocumentSymbol] {
            (0..<300).map { symbol("function\($0)", (line + $0 * 4)...(line + $0 * 4 + 2)) }
        }
        let outline = outline(functions(from: 0))
        let window = mount(outline)
        defer { window.contentView = nil }
        outline.moveCaret(toLine: 2)
        settle(window)
        let list = try XCTUnwrap(scrollView(in: window.contentView))
        list.contentView.scroll(to: NSPoint(x: 0, y: 3000))
        list.reflectScrolledClipView(list.contentView)
        settle(window)
        let top = try XCTUnwrap(rowsOnScreen(list, window).first)
        XCTAssertNotEqual(top, "Jump to symbol function0", "the list never scrolled")

        // Two functions were typed above everything, so the caret's own moved down.
        outline.textChanged(in: "/outline.ts", editedLine: 0, lineDelta: 8)
        outline.moveCaret(toLine: 10)
        answer = [symbol("new1", 0...2), symbol("new2", 4...6)] + functions(from: 8)
        outline.textSettled(in: "/outline.ts")
        wait { outline.rows.first?.name == "new1" }
        settle(window)

        XCTAssertEqual(rowsOnScreen(list, window).first, top, "the list moved")
        XCTAssertGreaterThan(list.contentView.bounds.minY, 3020, "the rows added above were never laid out")
        let highlighted = outline.rows.filter { outline.highlight(for: $0.id).isActive }.map(\.name)
        XCTAssertEqual(highlighted, ["function0"])
        XCTAssertEqual(outline.currentRow, try id("function0", in: outline))
    }

    private func scrollView(in view: NSView?) -> NSScrollView? {
        view as? NSScrollView ?? view?.subviews.lazy.compactMap { self.scrollView(in: $0) }.first
    }

    private func rowsOnScreen(_ list: NSScrollView, _ window: NSWindow) -> [String] {
        let frame = window.convertToScreen(list.convert(list.bounds, to: nil)).insetBy(dx: 0, dy: 2)
        guard let content = window.contentView else { return [] }
        return AccessibilityProbe.texts(in: content, inside: frame).filter { $0.hasPrefix("Jump to symbol") }
    }

    func testAListThatComesBackShowsTheLatestSymbolsAndTheCaret() throws {
        let outline = outline([symbol("Class", 0...5, [symbol("a", 1...2)]), symbol("tail", 7...8)])
        outline.toggle(try id("Class", in: outline))
        outline.listDisappeared()
        XCTAssertEqual(outline.rows, [])
        XCTAssertNil(outline.currentRow)
        XCTAssertTrue(outline.hasSymbols, "the sidebar must keep the outline's header")

        outline.textChanged(in: "/outline.ts", editedLine: nil, lineDelta: nil)
        answer = [symbol("new", 0...1), symbol("Class", 2...7, [symbol("a", 3...4)]), symbol("tail", 9...10)]
        let requests = asked
        outline.textSettled(in: "/outline.ts")
        outline.moveCaret(toLine: 10)
        wait { asked > requests }
        XCTAssertEqual(outline.scope?.name, "tail")
        XCTAssertEqual(outline.rows, [], "an answer built rows nobody sees")

        outline.listAppeared()
        XCTAssertEqual(outline.rows.map(\.name), ["new", "Class", "tail"], "what was collapsed stays collapsed")
        XCTAssertEqual(outline.currentRow, try id("tail", in: outline))
    }

    // MARK: - VoiceOver

    func testVoiceOverCanJumpToASymbolAndCollapseIt() throws {
        let window = mount(outline([symbol("Outer", 4...10, [symbol("inner", 5...6)])]))
        defer { window.contentView = nil }

        let outer = try XCTUnwrap(element("Jump to symbol Outer", in: window))
        XCTAssertEqual(outer.accessibilityRole(), .button)
        XCTAssertEqual(outer.accessibilityValue() as? String, "Expanded")
        let inner = try XCTUnwrap(element("Jump to symbol inner", in: window))
        XCTAssertEqual(inner.accessibilityRole(), .button)
        XCTAssertNil(action("Collapse symbol", of: inner), "Only a symbol with children can collapse")

        let lines = MutexBox<[Int]>(initialState: [])
        let token = NotificationCenter.default.addObserver(forName: .editorScrollToLine, object: nil, queue: nil) {
            guard $0.userInfo?["filePath"] as? String == "/outline.ts" else { return }
            let line = $0.userInfo?["line"] as? Int ?? 0
            lines.withLock { $0.append(line) }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        XCTAssertTrue(outer.accessibilityPerformPress())
        XCTAssertEqual(lines.withLock { $0 }, [5])

        XCTAssertEqual(try XCTUnwrap(action("Collapse symbol", of: outer)).handler?(), true)
        TestWait.until("the symbol collapsed") {
            element("Jump to symbol Outer", in: window)?.accessibilityValue() as? String == "Collapsed"
                && element("Jump to symbol inner", in: window) == nil
        }
        let collapsed = try XCTUnwrap(element("Jump to symbol Outer", in: window))

        XCTAssertEqual(try XCTUnwrap(action("Expand symbol", of: collapsed)).handler?(), true)
        TestWait.until("the symbol inside shown again") { element("Jump to symbol inner", in: window) != nil }
        XCTAssertEqual(lines.withLock { $0 }, [5], "Collapsing must not move the editor")
    }

    func testVoiceOverCanCloseTheOutline() throws {
        let window = mount(outline([symbol("Outer", 4...10)]))
        defer { window.contentView = nil }
        let header = try XCTUnwrap(element("Collapse outline", in: window))
        XCTAssertEqual(header.accessibilityRole(), .button)
        XCTAssertTrue(header.accessibilityPerformPress())
        TestWait.until("the outline closed") {
            element("Expand outline", in: window) != nil && element("Jump to symbol Outer", in: window) == nil
        }
    }

    private var assistiveClient: Bool {
        get {
            let value = NSApplication.shared.perform(
                NSSelectorFromString("accessibilityAttributeValue:"), with: "AXEnhancedUserInterface")
            return (value?.takeUnretainedValue() as? NSNumber)?.boolValue ?? false
        }
        set {
            _ = NSApplication.shared.perform(
                NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                with: NSNumber(value: newValue), with: "AXEnhancedUserInterface")
        }
    }

    private func mount(_ outline: DocumentOutline) -> NSWindow {
        // SwiftUI builds its accessibility tree only once an assistive client asks for it.
        // That is a setting of the whole process, so later tests get the old value back.
        let before = assistiveClient
        assistiveClient = true
        XCTAssertTrue(assistiveClient)
        addTeardownBlock { @MainActor in
            self.assistiveClient = before
            XCTAssertEqual(self.assistiveClient, before)
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 260, height: 300), styleMask: [.borderless], backing: .buffered, defer: true
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: DocumentOutlineView(outline: outline)
        )
        settle(window)
        return window
    }

    private func settle(_ window: NSWindow) {
        TestWait.steady("the rows drawn", turns: 30) {
            window.contentView?.layoutSubtreeIfNeeded()
            return OutlineSymbolRow.bodyEvaluations
        }
    }

    private func action(_ name: String, of element: NSAccessibilityProtocol) -> NSAccessibilityCustomAction? {
        element.accessibilityCustomActions()?.first { $0.name == name }
    }

    private func element(_ label: String, in window: NSWindow) -> NSAccessibilityProtocol? {
        func search(_ node: Any) -> NSAccessibilityProtocol? {
            guard let node = node as? NSObject, node.responds(to: #selector(NSView.accessibilityChildren)) else { return nil }
            if node.responds(to: #selector(NSView.accessibilityLabel)),
               node.perform(#selector(NSView.accessibilityLabel))?.takeUnretainedValue() as? String == label {
                return unsafeBitCast(node, to: NSAccessibilityProtocol.self)
            }
            let children = node.perform(#selector(NSView.accessibilityChildren))?.takeUnretainedValue() as? [Any] ?? []
            return children.lazy.compactMap(search).first
        }
        return window.contentView.flatMap(search)
    }
}
#endif
