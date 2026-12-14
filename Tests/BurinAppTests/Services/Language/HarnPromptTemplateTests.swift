import XCTest
@testable import BurinApp

/// Scanner and tokenizer coverage for `.harn.prompt` template files.
final class HarnPromptTemplateTests: XCTestCase {
    private let highlighter = MultiLanguageHighlighter()

    // MARK: - Scanner

    func testScannerSplitsMarkdownFromDirective() {
        let segments = HarnPromptTemplateScanner.scan("Hello {{ name }} there")
        XCTAssertEqual(segments.map(\.text), ["Hello ", "{{ name }}", " there"])
        XCTAssertEqual(segments.map(\.kind), [.markdown, .directive(keyword: "name"), .markdown])
    }

    func testScannerRecognizesCommentAndWhitespaceControl() {
        let segments = HarnPromptTemplateScanner.scan("{{# note #}}{{- if x -}}")
        XCTAssertEqual(segments.map(\.kind), [.comment, .directive(keyword: "if")])
    }

    func testScannerTreatsRawBodyAsInert() {
        let segments = HarnPromptTemplateScanner.scan("{{ raw }}{{ if x }}{{ endraw }}")
        XCTAssertEqual(segments.map(\.kind), [.rawOpen, .rawBody, .rawClose])
        XCTAssertEqual(segments[1].text, "{{ if x }}")
    }

    func testScannerIgnoresBracesInsideDirectiveStrings() {
        let segments = HarnPromptTemplateScanner.scan(#"{{ include "a}}b" }}tail"#)
        XCTAssertEqual(segments.map(\.text), [#"{{ include "a}}b" }}"#, "tail"])
    }

    func testScannerLeavesUnclosedDirectiveAsMarkdown() {
        let segments = HarnPromptTemplateScanner.scan("a {{ if x")
        XCTAssertEqual(segments.map(\.kind), [.markdown])
    }

    func testScannerTracksLineNumbers() {
        let segments = HarnPromptTemplateScanner.scan("one\ntwo\n{{# a\nb #}}\nend")
        guard let comment = segments.first(where: { $0.kind == .comment }) else {
            return XCTFail("expected a comment segment")
        }
        XCTAssertEqual(comment.lineRange, 2...3)
    }

    /// Every consumer slices the source through these segments, so losing or
    /// duplicating a byte here would corrupt both highlighting and folding.
    func testScannerSegmentsReproduceSource() {
        let source = """
        # Heading

        {{# a note #}}
        {{ if ready }}
        Body with {{ value | upper }}.
        {{ end }}
        {{ raw }}literal {{ braces }}{{ endraw }}
        """
        XCTAssertEqual(HarnPromptTemplateScanner.scan(source).map(\.text).joined(), source)
    }

    // MARK: - Tokenizer

    func testMarkdownBodyStillHighlights() {
        let tokens = highlighter.highlightCode("# Title\n\ntext", language: "harn-prompt")
        XCTAssertEqual(tokens.first(where: { $0.0 == "Title" })?.1, .keyword)
    }

    func testCommentIsOneCommentToken() {
        let tokens = highlighter.highlightCode("{{# hidden #}}", language: "harn-prompt")
        XCTAssertEqual(tokens.map(\.1), [.comment])
    }

    func testDirectiveKeywordsAndDelimiters() {
        let tokens = highlighter.highlightCode("{{ if ready }}", language: "harn-prompt")
        XCTAssertEqual(tokens.first?.0, "{{")
        XCTAssertEqual(tokens.first?.1, .punctuation)
        XCTAssertEqual(tokens.first(where: { $0.0 == "if" })?.1, .keyword)
        XCTAssertEqual(tokens.first(where: { $0.0 == "ready" })?.1, .variable)
        XCTAssertEqual(tokens.last?.0, "}}")
    }

    func testKnownFilterIsAFunctionAndUnknownIsNot() {
        let known = highlighter.highlightCode("{{ name | upper }}", language: "harn-prompt")
        XCTAssertEqual(known.first(where: { $0.0 == "upper" })?.1, .function)

        let unknown = highlighter.highlightCode("{{ name | uppercase }}", language: "harn-prompt")
        XCTAssertEqual(unknown.first(where: { $0.0 == "uppercase" })?.1, .variable)
    }

    /// `||` is the or-operator, so the word after it is not a filter name.
    func testOrOperatorDoesNotOpenAFilterPosition() {
        let tokens = highlighter.highlightCode("{{ if a || upper }}", language: "harn-prompt")
        XCTAssertEqual(tokens.first(where: { $0.0 == "||" })?.1, .operator)
        XCTAssertEqual(tokens.first(where: { $0.0 == "upper" })?.1, .variable)
    }

    func testStringAndNumberLiterals() {
        let tokens = highlighter.highlightCode(#"{{ include "p.harn.prompt" with { n: 12 } }}"#,
                                               language: "harn-prompt")
        XCTAssertEqual(tokens.first(where: { $0.0 == #""p.harn.prompt""# })?.1, .string)
        XCTAssertEqual(tokens.first(where: { $0.0 == "12" })?.1, .number)
        XCTAssertEqual(tokens.first(where: { $0.0 == "with" })?.1, .keyword)
    }

    func testRawBodyIsNotTokenizedAsTemplate() {
        let tokens = highlighter.highlightCode("{{ raw }}{{ if x }}{{ endraw }}", language: "harn-prompt")
        XCTAssertEqual(tokens.first(where: { $0.0 == "{{ if x }}" })?.1, .text)
        XCTAssertEqual(tokens.first?.1, .keyword, "raw delimiters read as keywords")
    }

    /// The tokenizer must be text-preserving; the editor renders its output as
    /// the document.
    func testTokenTextReproducesSource() {
        let source = "# T\n\n{{ if a }}x {{ b | trim }}{{ end }}\n{{# c #}}"
        let tokens = highlighter.highlightCode(source, language: "harn-prompt")
        XCTAssertEqual(tokens.map(\.0).joined(), source)
    }
}
