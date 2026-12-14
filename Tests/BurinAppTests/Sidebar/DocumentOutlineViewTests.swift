import XCTest
@testable import BurinApp
import LSPClient

/// Covers the stable outline identities used to preserve outline expansion state.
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
}
