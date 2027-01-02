import LSPClient
import XCTest
@testable import BurinApp

@MainActor
final class TypeScriptSymbolsTests: XCTestCase {
    /// The TypeScript server calls a type alias a variable.
    func testOnlyATypeAliasChangesItsKind() {
        let text = """
        export type Item = { type: string };
        namespace Shop {
          type Price = number;
          const price = 1;
        }
        """
        let inner = [symbol("Price", line: 2, character: 7), symbol("price", line: 3, character: 8)]
        let symbols = [symbol("Item", line: 0, character: 12), symbol("type", line: 0, character: 21), symbol("Shop", line: 1, character: 10, inner)]
            .namingTypeAliases(in: text)
        XCTAssertEqual(symbols.map(\.kind), [26, 13, 13])
        XCTAssertEqual(symbols[2].children.map(\.kind), [26, 13])
        XCTAssertNotNil(OutlineSymbolRow.kindIcons[26])
        XCTAssertNotNil(OutlineSymbolRow.kindIcons[7], "a property")
    }

    private func symbol(_ name: String, line: Int, character: Int, _ children: [LSPDocumentSymbol] = []) -> LSPDocumentSymbol {
        let start = LSPPosition(line: line, character: character)
        let range = LSPRange(start: start, end: LSPPosition(line: line, character: character + name.count))
        return LSPDocumentSymbol(name: name, detail: nil, kind: 13, range: range, selectionRange: range, children: children)
    }
}
