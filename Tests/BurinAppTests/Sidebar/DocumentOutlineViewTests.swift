import SwiftUI
import XCTest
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
        outline.show("/outline.ts")
        wait { !outline.rows.isEmpty || symbols.isEmpty && asked > 0 }
        return outline
    }

    private func wait(until isDone: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !isDone(), Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    private func id(_ name: String, in outline: DocumentOutline) throws -> Int {
        try XCTUnwrap(outline.rows.first { $0.name == name }?.id, name)
    }

    private func jumpLine(_ name: String, in outline: DocumentOutline) throws -> Int? {
        var line: Int?
        let token = NotificationCenter.default.addObserver(forName: .editorScrollToLine, object: nil, queue: nil) {
            line = $0.userInfo?["line"] as? Int
        }
        defer { NotificationCenter.default.removeObserver(token) }
        outline.jump(to: try id(name, in: outline))
        return line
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
        outline.show("/outline.ts")
        wait { reply != nil }
        outline.textChanged(in: "/outline.ts", editedLine: 0, lineDelta: 1)
        reply?.resume(returning: [symbol("stale", 0...1)])
        reply = nil
        wait { false || !outline.rows.isEmpty || reply != nil }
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
        wait { asked > 1 && false }
        XCTAssertEqual(asked, 1)

        asked = 0
        let eager = outline([], emptyRetryInterval: .zero)
        answer = [symbol("late", 0...1)]
        eager.moveCaret(toLine: 2)
        wait { !eager.rows.isEmpty }
        XCTAssertEqual(eager.rows.map(\.name), ["late"])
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

        func cost(_ change: () -> Void) -> (milliseconds: Double, rows: Int) {
            OutlineSymbolRow.bodyEvaluations = 0
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            change()
            window.contentView?.layoutSubtreeIfNeeded()
            let spent = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6
            settle(window)
            return (spent, OutlineSymbolRow.bodyEvaluations)
        }
        func median(_ change: @escaping () -> Void) -> (milliseconds: Double, rows: Int) {
            let all = (0..<9).map { _ in cost(change) }
            return (all.map(\.milliseconds).sorted()[4], all.map(\.rows).max() ?? 0)
        }
        var line = 5
        let sameLine = median {
            outline.textChanged(in: "/outline.ts", editedLine: line - 1, lineDelta: 0)
            outline.moveCaret(toLine: line)
        }
        let newLine = median {
            outline.textChanged(in: "/outline.ts", editedLine: line - 1, lineDelta: 1)
            line += 1
            outline.moveCaret(toLine: line)
        }
        let requests = asked
        answer = (0..<6250).map { symbol("function\($0)", ($0 == 0 ? 0 : $0 * 16 + 9)...($0 * 16 + 21)) }
        let answered = cost {
            outline.textSettled(in: "/outline.ts")
            wait { asked > requests }
        }
        print("OUTLINE same line \(sameLine) new line \(newLine) answer rows \(answered.rows)")
        XCTAssertEqual(sameLine.rows, 0)
        XCTAssertEqual(newLine.rows, 0)
        XCTAssertEqual(answered.rows, 0, "only lines changed")
        XCTAssertEqual(try jumpLine("function1", in: outline), 26)

        let entered = cost { outline.moveCaret(toLine: 27) }
        XCTAssertEqual(entered.rows, 2, "the row the caret left and the one it entered")
    }
    #endif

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

        var lines: [Int] = []
        let token = NotificationCenter.default.addObserver(forName: .editorScrollToLine, object: nil, queue: nil) {
            if $0.userInfo?["filePath"] as? String == "/outline.ts" { lines.append($0.userInfo?["line"] as? Int ?? 0) }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        XCTAssertTrue(outer.accessibilityPerformPress())
        XCTAssertEqual(lines, [5])

        XCTAssertEqual(try XCTUnwrap(action("Collapse symbol", of: outer)).handler?(), true)
        settle(window)
        let collapsed = try XCTUnwrap(element("Jump to symbol Outer", in: window))
        XCTAssertEqual(collapsed.accessibilityValue() as? String, "Collapsed")
        XCTAssertNil(element("Jump to symbol inner", in: window))

        XCTAssertEqual(try XCTUnwrap(action("Expand symbol", of: collapsed)).handler?(), true)
        settle(window)
        XCTAssertNotNil(element("Jump to symbol inner", in: window))
        XCTAssertEqual(lines, [5], "Collapsing must not move the editor")
    }

    func testVoiceOverCanCloseTheOutline() throws {
        let window = mount(outline([symbol("Outer", 4...10)]))
        defer { window.contentView = nil }
        let header = try XCTUnwrap(element("Collapse outline", in: window))
        XCTAssertEqual(header.accessibilityRole(), .button)
        XCTAssertTrue(header.accessibilityPerformPress())
        settle(window)
        XCTAssertNotNil(element("Expand outline", in: window))
        XCTAssertNil(element("Jump to symbol Outer", in: window))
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
        let deadline = Date().addingTimeInterval(0.4)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            window.contentView?.layoutSubtreeIfNeeded()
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
