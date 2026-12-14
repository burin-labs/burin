import XCTest
@testable import BurinApp

final class MultiLanguageHighlighterTests: XCTestCase {
    let highlighter = MultiLanguageHighlighter()

    // MARK: - Swift Highlighting (via SwiftSyntaxHighlighter fallback)

    func testSwiftKeywords() {
        let tokens = highlighter.highlightCode("func hello() { return }", language: "swift")
        let funcToken = tokens.first(where: { $0.0 == "func" })
        XCTAssertNotNil(funcToken)
        XCTAssertEqual(funcToken?.1, .keyword)
    }

    // MARK: - TypeScript

    func testTypeScriptKeywords() {
        let tokens = highlighter.highlightCode("const x = async () => {}", language: "ts")
        let constToken = tokens.first(where: { $0.0 == "const" })
        XCTAssertNotNil(constToken)
        XCTAssertEqual(constToken?.1, .keyword)

        let asyncToken = tokens.first(where: { $0.0 == "async" })
        XCTAssertNotNil(asyncToken)
        XCTAssertEqual(asyncToken?.1, .keyword)
    }

    func testTypeScriptTypes() {
        let tokens = highlighter.highlightCode("let x: Promise<string>", language: "ts")
        let promiseToken = tokens.first(where: { $0.0 == "Promise" })
        XCTAssertNotNil(promiseToken)
        XCTAssertEqual(promiseToken?.1, .type)
    }

    func testTypeScriptStrings() {
        let tokens = highlighter.highlightCode("let s = \"hello world\"", language: "ts")
        let stringToken = tokens.first(where: { $0.1 == .string })
        XCTAssertNotNil(stringToken, "Should detect string literal")
    }

    func testTypeScriptComment() {
        let tokens = highlighter.highlightCode("// a comment", language: "ts")
        let commentToken = tokens.first(where: { $0.1 == .comment })
        XCTAssertNotNil(commentToken, "Should detect comment")
    }

    // MARK: - Python

    func testPythonKeywords() {
        let tokens = highlighter.highlightCode("def hello():\n    pass", language: "py")
        let defToken = tokens.first(where: { $0.0 == "def" })
        XCTAssertNotNil(defToken)
        XCTAssertEqual(defToken?.1, .keyword)

        let passToken = tokens.first(where: { $0.0 == "pass" })
        XCTAssertNotNil(passToken)
        XCTAssertEqual(passToken?.1, .keyword)
    }

    func testPythonHashComment() {
        let tokens = highlighter.highlightCode("# this is a comment", language: "py")
        let commentToken = tokens.first(where: { $0.1 == .comment })
        XCTAssertNotNil(commentToken, "Should detect hash comment in Python")
    }

    // MARK: - JSON

    func testJSONStringKeys() {
        let tokens = highlighter.highlightCode("{\"name\": \"value\"}", language: "json")
        let stringTokens = tokens.filter { $0.1 == .string }
        XCTAssertGreaterThanOrEqual(stringTokens.count, 1, "Should detect JSON strings")
    }

    func testJSONNumbers() {
        let tokens = highlighter.highlightCode("{\"count\": 42}", language: "json")
        let numberToken = tokens.first(where: { $0.1 == .number })
        XCTAssertNotNil(numberToken, "Should detect JSON numbers")
    }

    func testJSONBooleans() {
        let tokens = highlighter.highlightCode("{\"active\": true}", language: "json")
        let boolToken = tokens.first(where: { $0.0 == "true" })
        XCTAssertNotNil(boolToken)
        XCTAssertEqual(boolToken?.1, .constant, "true/false/null are built-in constants in JSON")
    }

    // MARK: - Markdown

    func testMarkdownHeaders() {
        let tokens = highlighter.highlightCode("# Hello World", language: "md")
        // Headers should be detected as keyword type
        let headerToken = tokens.first(where: { $0.1 == .keyword })
        XCTAssertNotNil(headerToken, "Should detect markdown headers")
    }

    // MARK: - Shell

    func testShellKeywords() {
        let tokens = highlighter.highlightCode("if [ -f file ]; then echo hi; fi", language: "sh")
        let ifToken = tokens.first(where: { $0.0 == "if" })
        XCTAssertNotNil(ifToken)
        XCTAssertEqual(ifToken?.1, .keyword)
    }

    func testShellHashComment() {
        let tokens = highlighter.highlightCode("# comment\necho hello", language: "sh")
        let commentToken = tokens.first(where: { $0.1 == .comment })
        XCTAssertNotNil(commentToken, "Should detect shell comments")
    }

    // MARK: - Attributed String Generation

    func testAttributedStringForTypeScript() {
        let code = "const x: number = 42;"
        let colors = ThemeColors.builtIn(pack: .cornflowerGarden, scheme: .dark)
        let attributed = highlighter.getAttributedString(for: code, language: "ts", colors: colors)
        XCTAssertGreaterThan(attributed.length, 0)

        var attributeCount = 0
        attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) { _, _, _ in
            attributeCount += 1
        }
        XCTAssertGreaterThan(attributeCount, 0, "Should have syntax highlighting attributes")
    }

    func testAttributedStringForPython() {
        let code = "def greet(name: str) -> str:\n    return f\"Hello {name}\""
        let colors = ThemeColors.builtIn(pack: .cornflowerGarden, scheme: .dark)
        let attributed = highlighter.getAttributedString(for: code, language: "py", colors: colors)
        XCTAssertGreaterThan(attributed.length, 0)
    }

    func testAttributedStringForJSON() {
        let code = "{\"key\": \"value\", \"count\": 42, \"active\": true}"
        let colors = ThemeColors.builtIn(pack: .cornflowerGarden, scheme: .dark)
        let attributed = highlighter.getAttributedString(for: code, language: "json", colors: colors)
        XCTAssertGreaterThan(attributed.length, 0)
    }

    // MARK: - Unknown Language Fallback

    func testUnknownLanguageFallback() {
        let code = "some random text here"
        let colors = ThemeColors.builtIn(pack: .cornflowerGarden, scheme: .dark)
        let attributed = highlighter.getAttributedString(for: code, language: "xyz", colors: colors)
        XCTAssertGreaterThan(attributed.length, 0, "Unknown language should still produce attributed string")
    }

    // MARK: - Empty Input

    func testEmptyCode() {
        let tokens = highlighter.highlightCode("", language: "swift")
        // Should handle gracefully
        XCTAssertTrue(tokens.isEmpty || tokens.allSatisfy { $0.0.isEmpty || $0.1 == .text })
    }

    // MARK: - HTML with embedded CSS

    func testHTMLEmbeddedCSSHighlighting() {
        let html = """
        <html>
        <head>
        <style>
        body { color: red; }
        .main { display: flex; }
        </style>
        </head>
        </html>
        """
        let tokens = highlighter.highlightCode(html, language: "html")
        let allText = tokens.map(\.0).joined()

        // Verify the full content is preserved
        XCTAssertEqual(allText, html)

        // CSS property names inside <style> should be tokenized (not plain .text)
        // Look for CSS-specific tokens like punctuation braces from CSS tokenizer
        let cssTokenTypes = Set(tokens.filter { $0.0 == "{" || $0.0 == "}" }.map(\.1))
        XCTAssertTrue(cssTokenTypes.contains(.punctuation),
            "CSS braces inside <style> should be tokenized as punctuation")
    }

    func testHTMLEmbeddedScriptHighlighting() {
        let html = """
        <html>
        <script>
        const x = 42;
        function hello() { return x; }
        </script>
        </html>
        """
        let tokens = highlighter.highlightCode(html, language: "html")
        let allText = tokens.map(\.0).joined()

        // Verify content is preserved
        XCTAssertEqual(allText, html)

        // JS keywords inside <script> should be highlighted
        let constToken = tokens.first(where: { $0.0 == "const" })
        XCTAssertNotNil(constToken, "const keyword inside <script> should be tokenized")
        if let constToken = constToken {
            XCTAssertEqual(constToken.1, .keyword,
                "const inside <script> should be highlighted as keyword")
        }
    }

    func testHTMLWithoutEmbeddedLanguages() {
        let html = "<div class=\"main\"><p>Hello</p></div>"
        let tokens = highlighter.highlightCode(html, language: "html")
        let allText = tokens.map(\.0).joined()
        XCTAssertEqual(allText, html)

        // Tag names should be keywords
        let divToken = tokens.first(where: { $0.0 == "div" })
        XCTAssertNotNil(divToken)
        XCTAssertEqual(divToken?.1, .keyword)
    }
}
