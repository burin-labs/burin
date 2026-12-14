import XCTest
@testable import BurinApp

final class ChatContentBlockParserTests: XCTestCase {

    // MARK: - Plain Text

    func testPlainTextReturnsSingleTextBlock() {
        let blocks = ChatContentBlockParser.parse("Hello, world!")
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0].blockType, .text)
        XCTAssertTrue(blocks[0].rawContent.contains("Hello, world!"))
    }

    // MARK: - Code Block with Language

    func testCodeBlockWithLanguage() {
        let input = """
        ```swift
        let x = 42
        ```
        """
        let blocks = ChatContentBlockParser.parse(input)
        let codeBlocks = blocks.filter {
            if case .codeBlock = $0.blockType { return true }
            return false
        }
        XCTAssertEqual(codeBlocks.count, 1)
        XCTAssertEqual(codeBlocks[0].blockType, .codeBlock(language: "swift"))
        XCTAssertTrue(codeBlocks[0].rawContent.contains("let x = 42"))
    }

    // MARK: - Mermaid Code Block

    func testMermaidCodeBlockReturnsMermaidDiagram() {
        let input = """
        ```mermaid
        graph TD
            A --> B
        ```
        """
        let blocks = ChatContentBlockParser.parse(input)
        let mermaidBlocks = blocks.filter { $0.blockType == .mermaidDiagram }
        XCTAssertEqual(mermaidBlocks.count, 1)
        XCTAssertTrue(mermaidBlocks[0].rawContent.contains("graph TD"))
    }

    // MARK: - Multiple Blocks

    func testMultipleBlocksTextCodeText() {
        let input = """
        Here is some code:
        ```python
        print("hello")
        ```
        That was python.
        """
        let blocks = ChatContentBlockParser.parse(input)
        // Should have: text, code, text
        XCTAssertGreaterThanOrEqual(blocks.count, 3)

        // First block should be text
        XCTAssertEqual(blocks[0].blockType, .text)
        XCTAssertTrue(blocks[0].rawContent.contains("Here is some code"))

        // Find the code block
        let codeBlock = blocks.first {
            if case .codeBlock = $0.blockType { return true }
            return false
        }
        XCTAssertNotNil(codeBlock)
        XCTAssertEqual(codeBlock?.blockType, .codeBlock(language: "python"))
        XCTAssertTrue(codeBlock?.rawContent.contains("print") ?? false)

        // Last block should contain "That was python"
        let lastText = blocks.last { $0.blockType == .text }
        XCTAssertNotNil(lastText)
        XCTAssertTrue(lastText?.rawContent.contains("That was python") ?? false)
    }

    // MARK: - Markdown Table Detection

    func testMarkdownTableDetection() {
        let input = """
        | Name | Age |
        |------|-----|
        | Alice | 30 |
        | Bob | 25 |
        """
        let blocks = ChatContentBlockParser.parse(input)
        let tableBlocks = blocks.filter { $0.blockType == .table }
        XCTAssertEqual(tableBlocks.count, 1)

        if let table = tableBlocks[0] as? TableBlock {
            XCTAssertEqual(table.headers, ["Name", "Age"])
            XCTAssertEqual(table.rows.count, 2)
            XCTAssertEqual(table.rows[0][0], "Alice")
            XCTAssertEqual(table.rows[1][0], "Bob")
        } else {
            XCTFail("Expected TableBlock")
        }
    }

    // MARK: - Empty String

    func testEmptyStringReturnsEmptyBlocks() {
        let blocks = ChatContentBlockParser.parse("")
        XCTAssertTrue(blocks.isEmpty)
    }

    // MARK: - Nested Code Blocks (code inside text)

    func testNestedCodeBlocksTextSurroundsCode() {
        let input = """
        Before code.
        ```javascript
        console.log("hi");
        ```
        After code.
        ```typescript
        const x: number = 1;
        ```
        Final text.
        """
        let blocks = ChatContentBlockParser.parse(input)

        let textBlocks = blocks.filter { $0.blockType == .text }
        let codeBlocks = blocks.filter {
            if case .codeBlock = $0.blockType { return true }
            return false
        }

        XCTAssertGreaterThanOrEqual(textBlocks.count, 2)
        XCTAssertEqual(codeBlocks.count, 2)
        XCTAssertEqual(codeBlocks[0].blockType, .codeBlock(language: "javascript"))
        XCTAssertEqual(codeBlocks[1].blockType, .codeBlock(language: "typescript"))
    }

    // MARK: - Code Block Without Language Tag

    func testCodeBlockWithoutLanguageTag() {
        let input = """
        ```
        some code here
        ```
        """
        let blocks = ChatContentBlockParser.parse(input)
        let codeBlocks = blocks.filter {
            if case .codeBlock = $0.blockType { return true }
            return false
        }
        XCTAssertEqual(codeBlocks.count, 1)
        XCTAssertEqual(codeBlocks[0].blockType, .codeBlock(language: nil))
        XCTAssertTrue(codeBlocks[0].rawContent.contains("some code here"))
    }

    // MARK: - Mermaid Case Insensitivity

    func testMermaidCaseInsensitive() {
        let input = """
        ```Mermaid
        sequenceDiagram
            A->>B: Hello
        ```
        """
        let blocks = ChatContentBlockParser.parse(input)
        let mermaidBlocks = blocks.filter { $0.blockType == .mermaidDiagram }
        XCTAssertEqual(mermaidBlocks.count, 1)
    }

    // MARK: - Unclosed Code Block

    func testUnclosedCodeBlockTreatedAsCode() {
        let input = """
        ```python
        print("no close")
        """
        let blocks = ChatContentBlockParser.parse(input)
        let codeBlocks = blocks.filter {
            if case .codeBlock = $0.blockType { return true }
            return false
        }
        XCTAssertEqual(codeBlocks.count, 1)
        XCTAssertTrue(codeBlocks[0].rawContent.contains("print"))
    }

    // MARK: - ChatBlockType Equality

    func testChatBlockTypeEquality() {
        XCTAssertEqual(ChatBlockType.text, ChatBlockType.text)
        XCTAssertEqual(ChatBlockType.mermaidDiagram, ChatBlockType.mermaidDiagram)
        XCTAssertEqual(ChatBlockType.table, ChatBlockType.table)
        XCTAssertEqual(ChatBlockType.codeBlock(language: "swift"), ChatBlockType.codeBlock(language: "swift"))
        XCTAssertNotEqual(ChatBlockType.codeBlock(language: "swift"), ChatBlockType.codeBlock(language: "python"))
        XCTAssertNotEqual(ChatBlockType.text, ChatBlockType.table)
    }
}
