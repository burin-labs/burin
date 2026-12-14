import XCTest
@testable import BurinApp

@MainActor
final class MarkdownTextBlockViewTests: XCTestCase {
    private func rendered(_ markdown: String) throws -> String {
        let parsed = try AttributedString(
            markdown: markdown.replacingOccurrences(of: "\n", with: "  \n"),
            options: .init(interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible)
        )
        return String(MarkdownTextBlockView.flattenedBlocks(parsed).characters)
    }

    // A reply's bullet list rendered as one run-on line ("ErrNotFound.internal/store/types.go:").
    func testListItemsKeepTheirLinesAndMarkers() throws {
        let text = try rendered("""
        - **`store.go`**: Defines `ErrNotFound`.
        - **`types.go`**: Persisted state.
        """)
        XCTAssertEqual(text, "• store.go: Defines ErrNotFound.\n• types.go: Persisted state.")
    }

    func testOrderedAndNestedListsKeepNumbersAndIndent() throws {
        let text = try rendered("""
        1. First
        2. Second
            - Detail
        """)
        XCTAssertEqual(text, "1. First\n2. Second\n    • Detail")
    }

    func testPlainParagraphIsUnchanged() throws {
        XCTAssertEqual(try rendered("Just **one** line."), "Just one line.")
    }
}
