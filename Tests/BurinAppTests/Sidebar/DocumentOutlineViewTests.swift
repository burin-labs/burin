#if DEBUG // uses hooks that release builds leave out
import SwiftUI
import XCTest
import BurinCore
@testable import BurinApp
import LSPClient

/// Covers outline identities, the flat row list, and that only rows on screen are built.
final class DocumentOutlineViewTests: XCTestCase {
    func testOutlineSymbolIdentityMatchesStableSymbolShape() {
        let symbol = LSPDocumentSymbol(
            name: "render",
            detail: nil,
            kind: 12,
            range: LSPRange(
                start: LSPPosition(line: 10, character: 4),
                end: LSPPosition(line: 20, character: 1)
            ),
            selectionRange: LSPRange(
                start: LSPPosition(line: 10, character: 9),
                end: LSPPosition(line: 10, character: 15)
            ),
            children: []
        )

        let first = OutlineSymbolIdentity(symbol: symbol)
        let second = OutlineSymbolIdentity(symbol: symbol)

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.name, "render")
        XCTAssertEqual(first.kind, 12)
        XCTAssertEqual(first.startLine, 10)
        XCTAssertEqual(first.endLine, 20)
    }

    func testOutlineSymbolIdentityDiffersForDifferentRanges() {
        let base = LSPDocumentSymbol(
            name: "render",
            detail: nil,
            kind: 12,
            range: LSPRange(
                start: LSPPosition(line: 10, character: 4),
                end: LSPPosition(line: 20, character: 1)
            ),
            selectionRange: LSPRange(
                start: LSPPosition(line: 10, character: 9),
                end: LSPPosition(line: 10, character: 15)
            ),
            children: []
        )
        let moved = LSPDocumentSymbol(
            name: "render",
            detail: nil,
            kind: 12,
            range: LSPRange(
                start: LSPPosition(line: 11, character: 4),
                end: LSPPosition(line: 22, character: 1)
            ),
            selectionRange: LSPRange(
                start: LSPPosition(line: 11, character: 9),
                end: LSPPosition(line: 11, character: 15)
            ),
            children: []
        )

        XCTAssertNotEqual(OutlineSymbolIdentity(symbol: base), OutlineSymbolIdentity(symbol: moved))
    }

    private func symbol(_ name: String, _ lines: ClosedRange<Int>, _ children: [LSPDocumentSymbol] = []) -> LSPDocumentSymbol {
        let range = LSPRange(
            start: LSPPosition(line: lines.lowerBound, character: 0),
            end: LSPPosition(line: lines.upperBound, character: 1)
        )
        return LSPDocumentSymbol(name: name, detail: nil, kind: 12, range: range, selectionRange: range, children: children)
    }

    func testRowsFollowTheDocumentAndLeaveOutTheChildrenOfClosedSymbols() {
        let inner = symbol("Inner", 2...6, [symbol("deep", 3...4)])
        let symbols = [symbol("Outer", 0...10, [inner, symbol("last", 7...8)]), symbol("after", 12...14)]

        let open = OutlineRow.rows(for: symbols, collapsed: [])
        XCTAssertEqual(open.map(\.symbol.name), ["Outer", "Inner", "deep", "last", "after"])
        XCTAssertEqual(open.map(\.depth), [0, 1, 2, 1, 0])

        let closed = OutlineRow.rows(for: symbols, collapsed: [OutlineSymbolIdentity(symbol: inner)])
        XCTAssertEqual(closed.map(\.symbol.name), ["Outer", "Inner", "last", "after"])
        XCTAssertEqual(closed.map(\.isExpanded), [true, false, true, true])
    }

    func testCurrentRowIsTheDeepestListedSymbolAroundTheLine() {
        let inner = symbol("Inner", 2...6, [symbol("deep", 3...4)])
        let symbols = [symbol("Outer", 0...10, [inner])]
        let open = OutlineRow.rows(for: symbols, collapsed: [])
        let closed = OutlineRow.rows(for: symbols, collapsed: [OutlineSymbolIdentity(symbol: inner)])

        XCTAssertEqual(OutlineRow.current(in: open, line: 4)?.symbol.name, "deep")
        XCTAssertEqual(OutlineRow.current(in: closed, line: 4)?.symbol.name, "Inner")
        XCTAssertEqual(OutlineRow.current(in: open, line: 10)?.symbol.name, "Outer")
        XCTAssertNil(OutlineRow.current(in: open, line: 20))
    }

    func testSymbolsReportedTwiceKeepSeparateRows() {
        let rows = OutlineRow.rows(for: [symbol("same", 1...2), symbol("same", 1...2)], collapsed: [])
        XCTAssertEqual(Set(rows.map(\.id)).count, 2)
    }

    @MainActor
    func testNestedOutlineBuildsOnlyTheRowsOnScreen() {
        let methods = (0..<1000).map { symbol("method\($0)", ($0 * 3 + 1)...($0 * 3 + 2)) }
        let outline = DocumentOutlineView(symbols: [symbol("Big", 0...3002, methods)], currentLine: 1, filePath: "/big.ts")
        let hosting = NSHostingView(rootView: outline.frame(width: 260, height: 300))
        hosting.frame = NSRect(x: 0, y: 0, width: 260, height: 300)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        OutlineSymbolRow.bodyEvaluations = 0
        let deadline = Date().addingTimeInterval(0.5)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            hosting.layoutSubtreeIfNeeded()
        }
        window.contentView = nil

        XCTAssertGreaterThan(OutlineSymbolRow.bodyEvaluations, 5, "The outline never drew its rows")
        XCTAssertLessThan(OutlineSymbolRow.bodyEvaluations, 100)
    }

    // MARK: - VoiceOver

    @MainActor
    func testVoiceOverCanJumpToASymbolAndCollapseIt() throws {
        let window = mount([symbol("Outer", 4...10, [symbol("inner", 5...6)])])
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
        settle(window)
        let collapsed = try XCTUnwrap(element("Jump to symbol Outer", in: window))
        XCTAssertEqual(collapsed.accessibilityValue() as? String, "Collapsed")
        XCTAssertNil(element("Jump to symbol inner", in: window))

        XCTAssertEqual(try XCTUnwrap(action("Expand symbol", of: collapsed)).handler?(), true)
        settle(window)
        XCTAssertNotNil(element("Jump to symbol inner", in: window))
        XCTAssertEqual(lines.withLock { $0 }, [5], "Collapsing must not move the editor")
    }

    @MainActor
    func testVoiceOverCanCloseTheOutline() throws {
        let window = mount([symbol("Outer", 4...10)])
        defer { window.contentView = nil }
        let header = try XCTUnwrap(element("Collapse outline", in: window))
        XCTAssertEqual(header.accessibilityRole(), .button)
        XCTAssertTrue(header.accessibilityPerformPress())
        settle(window)
        XCTAssertNotNil(element("Expand outline", in: window))
        XCTAssertNil(element("Jump to symbol Outer", in: window))
    }

    @MainActor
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

    @MainActor
    private func mount(_ symbols: [LSPDocumentSymbol]) -> NSWindow {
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
            rootView: DocumentOutlineView(symbols: symbols, currentLine: 1, filePath: "/outline.ts")
        )
        settle(window)
        return window
    }

    @MainActor
    private func settle(_ window: NSWindow) {
        let deadline = Date().addingTimeInterval(0.4)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            window.contentView?.layoutSubtreeIfNeeded()
        }
    }

    @MainActor
    private func action(_ name: String, of element: NSAccessibilityProtocol) -> NSAccessibilityCustomAction? {
        element.accessibilityCustomActions()?.first { $0.name == name }
    }

    @MainActor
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
