import XCTest
@testable import BurinApp

/// Tests for hover tooltip parsing, bracket pair matching, and indent guide computation.
final class EditorPolishTests: XCTestCase {

    // MARK: - Hover Markdown Parser

    func testParseCodeBlockSignature() {
        let md = """
        ```typescript
        function greet(name: string): void
        ```
        """
        let content = HoverMarkdownParser.parse(md)
        XCTAssertEqual(content.symbolName, "greet")
        XCTAssertEqual(content.sections.count, 1)

        if case .codeSignature(let code) = content.sections[0] {
            XCTAssertTrue(code.contains("greet"))
        } else {
            XCTFail("Expected code signature section")
        }
    }

    func testParseCodeBlockWithDocs() {
        let md = """
        ```swift
        func calculate(x: Int) -> Int
        ```
        ---
        Calculates the result based on x.
        """
        let content = HoverMarkdownParser.parse(md)
        XCTAssertEqual(content.symbolName, "calculate")
        XCTAssertTrue(content.sections.count >= 3, "Expected signature + separator + docs")

        var hasDocs = false
        for section in content.sections {
            if case .documentation(let text) = section {
                XCTAssertTrue(text.contains("Calculates"))
                hasDocs = true
            }
        }
        XCTAssertTrue(hasDocs, "Expected documentation section")
    }

    func testParseMultipleCodeBlocks() {
        let md = """
        ```python
        def foo(bar: int) -> str
        ```
        Documentation here.
        ```python
        example = foo(42)
        ```
        """
        let content = HoverMarkdownParser.parse(md)
        XCTAssertEqual(content.symbolName, "foo")

        var codeBlockCount = 0
        for section in content.sections {
            switch section {
            case .codeSignature: codeBlockCount += 1
            case .codeBlock: codeBlockCount += 1
            default: break
            }
        }
        XCTAssertEqual(codeBlockCount, 2, "Expected signature + additional code block")
    }

    func testExtractSymbolNameFunc() {
        XCTAssertEqual(HoverMarkdownParser.extractSymbolName(from: "func doSomething()"), "doSomething")
    }

    func testExtractSymbolNameClass() {
        XCTAssertEqual(HoverMarkdownParser.extractSymbolName(from: "class MyClass"), "MyClass")
    }

    func testExtractSymbolNameConst() {
        XCTAssertEqual(HoverMarkdownParser.extractSymbolName(from: "const MAX_SIZE = 100"), "MAX_SIZE")
    }

    func testExtractSymbolNameVariable() {
        XCTAssertEqual(HoverMarkdownParser.extractSymbolName(from: "let count: Int"), "count")
    }

    func testExtractSymbolNamePlainWord() {
        XCTAssertEqual(HoverMarkdownParser.extractSymbolName(from: "someSymbol"), "someSymbol")
    }

    func testAttributedStringBasicText() {
        let attrStr = HoverMarkdownParser.attributedString(from: "Hello world", fontSize: 12)
        XCTAssertEqual(attrStr.string, "Hello world")
    }

    func testAttributedStringInlineCode() {
        let attrStr = HoverMarkdownParser.attributedString(from: "Use `myFunc` here", fontSize: 12)
        XCTAssertEqual(attrStr.string, "Use myFunc here")
    }
}
