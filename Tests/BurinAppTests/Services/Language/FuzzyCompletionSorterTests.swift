import XCTest
@testable import BurinApp
import LSPClient

final class FuzzyCompletionSorterTests: XCTestCase {

    // MARK: - sortCompletions

    func testSortCompletionsPrefersExactPrefix() {
        let items = [
            LSPCompletionItemWrapper(item: LSPCompletionItem(label: "fooBar", kind: nil, detail: nil, insertText: nil, documentation: nil)),
            LSPCompletionItemWrapper(item: LSPCompletionItem(label: "foo", kind: nil, detail: nil, insertText: nil, documentation: nil)),
            LSPCompletionItemWrapper(item: LSPCompletionItem(label: "afoo", kind: nil, detail: nil, insertText: nil, documentation: nil))
        ]

        let sorted = FuzzyCompletionSorter.sortCompletions(items: items, prefix: "foo")

        XCTAssertEqual(sorted[0].item.label, "foo", "Exact match should rank first")
        XCTAssertEqual(sorted[1].item.label, "fooBar", "Prefix match should rank second")
    }

    func testSortCompletionsExcludesNonMatches() {
        let items = [
            LSPCompletionItemWrapper(item: LSPCompletionItem(label: "apple", kind: nil, detail: nil, insertText: nil, documentation: nil)),
            LSPCompletionItemWrapper(item: LSPCompletionItem(label: "banana", kind: nil, detail: nil, insertText: nil, documentation: nil)),
            LSPCompletionItemWrapper(item: LSPCompletionItem(label: "apricot", kind: nil, detail: nil, insertText: nil, documentation: nil))
        ]

        let sorted = FuzzyCompletionSorter.sortCompletions(items: items, prefix: "app")

        XCTAssertEqual(sorted.count, 1, "Only 'apple' should match 'app'")
        XCTAssertEqual(sorted[0].item.label, "apple")
    }

    func testSortCompletionsEmptyPrefixReturnsSorted() {
        let items = [
            LSPCompletionItemWrapper(item: LSPCompletionItem(label: "zebra", kind: nil, detail: nil, insertText: nil, documentation: nil)),
            LSPCompletionItemWrapper(item: LSPCompletionItem(label: "alpha", kind: nil, detail: nil, insertText: nil, documentation: nil))
        ]

        let sorted = FuzzyCompletionSorter.sortCompletions(items: items, prefix: "")

        XCTAssertEqual(sorted.count, 2, "All items should be returned for empty prefix")
        XCTAssertEqual(sorted[0].item.label, "alpha", "Should be sorted alphabetically")
        XCTAssertEqual(sorted[1].item.label, "zebra")
    }

    func testSortCompletionsRecentlyUsedBoost() {
        let items = [
            LSPCompletionItemWrapper(item: LSPCompletionItem(label: "println", kind: nil, detail: nil, insertText: nil, documentation: nil)),
            LSPCompletionItemWrapper(item: LSPCompletionItem(label: "print", kind: nil, detail: nil, insertText: nil, documentation: nil))
        ]

        let sorted = FuzzyCompletionSorter.sortCompletions(
            items: items,
            prefix: "pri",
            recentlyUsed: ["println"]
        )

        XCTAssertEqual(sorted[0].item.label, "println",
                        "Recently used item should rank first despite longer name")
    }

    func testSortCompletionsSortTextTiebreaker() {
        let items = [
            LSPCompletionItemWrapper(item: LSPCompletionItem(label: "bar", kind: nil, detail: nil, insertText: nil, documentation: nil, sortText: "2")),
            LSPCompletionItemWrapper(item: LSPCompletionItem(label: "baz", kind: nil, detail: nil, insertText: nil, documentation: nil, sortText: "1"))
        ]

        let sorted = FuzzyCompletionSorter.sortCompletions(items: items, prefix: "ba")

        // Both have same length and prefix match; sortText should break the tie
        XCTAssertEqual(sorted[0].item.label, "baz", "Lower sortText should rank first as tiebreaker")
        XCTAssertEqual(sorted[1].item.label, "bar")
    }
}
