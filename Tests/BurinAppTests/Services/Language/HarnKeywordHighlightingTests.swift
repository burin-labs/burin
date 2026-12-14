import XCTest
@testable import BurinApp

/// Harn-specific keywords must reach the tree-sitter classifier, which is
/// shared across every grammar.
final class HarnKeywordHighlightingTests: XCTestCase {
    private let highlighter = MultiLanguageHighlighter()

    private func kind(of word: String, in source: String) -> TokenType? {
        highlighter.highlightCode(source, language: "harn").first { $0.0 == word }?.1
    }

    func testOrchestrationKeywordsHighlight() {
        let source = """
        pipeline build {
          retry 3 {
            let handle = spawn worker()
            emit "done"
          }
        }
        """
        for keyword in ["pipeline", "retry", "spawn", "emit"] {
            XCTAssertEqual(kind(of: keyword, in: source), .keyword, "keyword: \(keyword)")
        }
    }

    func testKeywordsSharedWithOtherLanguagesStillHighlight() {
        let source = "fn main() { let x = 1 }"
        XCTAssertEqual(kind(of: "fn", in: source), .keyword)
        XCTAssertEqual(kind(of: "let", in: source), .keyword)
    }
}
