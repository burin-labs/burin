import XCTest
@testable import BurinApp

/// Fold-range coverage for Harn prompt templates.
final class HarnPromptFoldingTests: XCTestCase {

    private func templateRanges(_ text: String) -> [FoldRange] {
        FoldRangeDetector.detectRanges(in: text, language: "harn-prompt")
            .filter { $0.kind == .templateBlock }
    }

    func testIfBlockFolds() {
        let ranges = templateRanges("""
        {{ if ready }}
        body
        {{ end }}
        """)
        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(ranges.first?.startLine, 0)
        XCTAssertEqual(ranges.first?.endLine, 2)
    }

    /// `if` and `for` are both closed by `{{ end }}`, so pairing is positional.
    func testNestedIfAndForPairByNesting() {
        let ranges = templateRanges("""
        {{ for item in items }}
        {{ if item }}
        body
        {{ end }}
        {{ end }}
        """).sorted { $0.startLine < $1.startLine }

        XCTAssertEqual(ranges.count, 2)
        XCTAssertEqual(ranges.map(\.startLine), [0, 1])
        XCTAssertEqual(ranges.map(\.endLine), [4, 3])
    }

    func testSectionFoldsToEndsection() {
        let ranges = templateRanges("""
        {{ section "task" }}
        body
        {{ endsection }}
        """)
        XCTAssertEqual(ranges.first?.endLine, 2)
    }

    func testRawBlockFolds() {
        let ranges = templateRanges("""
        {{ raw }}
        {{ if not_a_directive }}
        {{ endraw }}
        """)
        XCTAssertEqual(ranges.count, 1, "the raw body must not open a fold of its own")
        XCTAssertEqual(ranges.first?.endLine, 2)
    }

    func testUnbalancedBlockProducesNoFold() {
        XCTAssertTrue(templateRanges("{{ if a }}\nbody\n").isEmpty)
        XCTAssertTrue(templateRanges("{{ section \"task\" }}\nbody\n{{ end }}").isEmpty)
    }

    func testSingleLineBlockDoesNotFold() {
        XCTAssertTrue(templateRanges("{{ if a }}x{{ end }}").isEmpty)
    }

    func testMultiLineCommentFolds() {
        let ranges = FoldRangeDetector.detectRanges(in: "{{# line one\nline two #}}", language: "harn-prompt")
        XCTAssertEqual(ranges.filter { $0.kind == .comment }.count, 1)
    }

    /// A prompt is Markdown underneath, so heading folds apply alongside the
    /// template folds.
    func testMarkdownHeadingsStillFoldInPrompts() {
        let ranges = FoldRangeDetector.detectRanges(in: """
        # Heading

        body text
        """, language: "harn-prompt")
        XCTAssertEqual(ranges.filter { $0.kind == .heading }.count, 1)
    }

    func testMarkdownHeadingFoldingSurvivesTheRegistryMove() {
        for language in ["markdown", "md"] {
            let ranges = FoldRangeDetector.detectRanges(in: "# A\n\ntext", language: language)
            XCTAssertEqual(ranges.filter { $0.kind == .heading }.count, 1, "language: \(language)")
        }
    }
}
