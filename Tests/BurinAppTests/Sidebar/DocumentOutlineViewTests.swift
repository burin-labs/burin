#if DEBUG // uses hooks that release builds leave out
import SwiftUI
import XCTest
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
}
#endif
