import XCTest
@testable import BurinApp

final class CodeFoldingServiceTests: XCTestCase {

    // MARK: - FoldRange

    func testFoldRangeLineCount() {
        let range = FoldRange(startLine: 2, endLine: 5, kind: .braces)
        XCTAssertEqual(range.lineCount, 4)
    }

    func testFoldRangeEquality() {
        let a = FoldRange(startLine: 0, endLine: 10, kind: .braces)
        let b = FoldRange(startLine: 0, endLine: 10, kind: .comment)
        // Equality is based on startLine/endLine only
        XCTAssertEqual(a, b)
    }

    func testFoldRangeInequality() {
        let a = FoldRange(startLine: 0, endLine: 10, kind: .braces)
        let b = FoldRange(startLine: 1, endLine: 10, kind: .braces)
        XCTAssertNotEqual(a, b)
    }

    // MARK: - CodeFoldingState

    func testToggleFold() {
        let state = CodeFoldingState()
        XCTAssertFalse(state.isFolded(at: 5))
        state.toggleFold(at: 5)
        XCTAssertTrue(state.isFolded(at: 5))
        state.toggleFold(at: 5)
        XCTAssertFalse(state.isFolded(at: 5))
    }

    func testFoldAll() {
        let state = CodeFoldingState()
        state.foldRanges = [
            FoldRange(startLine: 0, endLine: 5, kind: .braces),
            FoldRange(startLine: 10, endLine: 15, kind: .braces)
        ]
        state.foldAll()
        XCTAssertTrue(state.isFolded(at: 0))
        XCTAssertTrue(state.isFolded(at: 10))
    }

    func testUnfoldAll() {
        let state = CodeFoldingState()
        state.foldedLines = [0, 5, 10]
        state.unfoldAll()
        XCTAssertTrue(state.foldedLines.isEmpty)
    }

    func testIsLineHidden() {
        let state = CodeFoldingState()
        state.foldRanges = [
            FoldRange(startLine: 2, endLine: 5, kind: .braces)
        ]
        state.foldedLines = [2]

        // Start line is visible
        XCTAssertFalse(state.isLineHidden(2))
        // Lines inside fold are hidden
        XCTAssertTrue(state.isLineHidden(3))
        XCTAssertTrue(state.isLineHidden(4))
        XCTAssertFalse(state.isLineHidden(5))
        // Lines outside fold are visible
        XCTAssertFalse(state.isLineHidden(1))
        XCTAssertFalse(state.isLineHidden(6))
    }

    func testVisibleLines() {
        let state = CodeFoldingState()
        state.foldRanges = [
            FoldRange(startLine: 1, endLine: 3, kind: .braces)
        ]
        state.foldedLines = [1]

        let visible = state.visibleLines(totalLines: 6)
        XCTAssertEqual(visible, [0, 1, 3, 4, 5])
    }

    func testMarkdownHeadingFoldHidesEntireSectionBody() {
        let state = CodeFoldingState()
        state.foldRanges = [
            FoldRange(startLine: 0, endLine: 4, kind: .heading)
        ]
        state.foldedLines = [0]

        XCTAssertFalse(state.isLineHidden(0))
        XCTAssertTrue(state.isLineHidden(1))
        XCTAssertTrue(state.isLineHidden(2))
        XCTAssertTrue(state.isLineHidden(3))
        XCTAssertTrue(state.isLineHidden(4))
    }

    func testFoldRangeAtLine() {
        let state = CodeFoldingState()
        let range = FoldRange(startLine: 5, endLine: 10, kind: .braces)
        state.foldRanges = [range]

        XCTAssertNotNil(state.foldRange(at: 5))
        XCTAssertNil(state.foldRange(at: 6))
    }

    // MARK: - FoldRangeDetector: Brace folding

    func testDetectBraceFolding() {
        let code = """
        func hello() {
            print("hi")
            print("bye")
        }
        """
        let ranges = FoldRangeDetector.detectRanges(in: code, language: "swift")
        let braceRanges = ranges.filter { $0.kind == .braces }
        XCTAssertEqual(braceRanges.count, 1)
        XCTAssertEqual(braceRanges[0].startLine, 0)
        XCTAssertEqual(braceRanges[0].endLine, 3)
    }

    func testDetectNestedBraceFolding() {
        let code = """
        class Foo {
            func bar() {
                if true {
                    print("x")
                }
            }
        }
        """
        let ranges = FoldRangeDetector.detectRanges(in: code, language: "swift")
        let braceRanges = ranges.filter { $0.kind == .braces }
        XCTAssertEqual(braceRanges.count, 3)
    }

    func testBracesInStringNotCounted() {
        let code = """
        let x = "{ not a fold }"
        let y = 42
        """
        let ranges = FoldRangeDetector.detectRanges(in: code, language: "swift")
        let braceRanges = ranges.filter { $0.kind == .braces }
        XCTAssertEqual(braceRanges.count, 0)
    }

    func testBracesInLineCommentNotCounted() {
        let code = """
        // { not a fold }
        let y = 42
        """
        let ranges = FoldRangeDetector.detectRanges(in: code, language: "swift")
        let braceRanges = ranges.filter { $0.kind == .braces }
        XCTAssertEqual(braceRanges.count, 0)
    }

    // MARK: - FoldRangeDetector: Comment folding

    func testDetectBlockCommentFolding() {
        let code = """
        /*
         * Multi-line
         * comment
         */
        let x = 1
        """
        let ranges = FoldRangeDetector.detectRanges(in: code, language: "swift")
        let commentRanges = ranges.filter { $0.kind == .comment }
        XCTAssertEqual(commentRanges.count, 1)
        XCTAssertEqual(commentRanges[0].startLine, 0)
        XCTAssertEqual(commentRanges[0].endLine, 3)
    }

    func testDetectConsecutiveLineCommentFolding() {
        let code = """
        // line 1
        // line 2
        // line 3
        let x = 1
        """
        let ranges = FoldRangeDetector.detectRanges(in: code, language: "swift")
        let commentRanges = ranges.filter { $0.kind == .comment }
        XCTAssertEqual(commentRanges.count, 1)
        XCTAssertEqual(commentRanges[0].startLine, 0)
        XCTAssertEqual(commentRanges[0].endLine, 2)
    }

    func testTwoLineCommentNotFolded() {
        let code = """
        // line 1
        // line 2
        let x = 1
        """
        let ranges = FoldRangeDetector.detectRanges(in: code, language: "swift")
        let commentRanges = ranges.filter { $0.kind == .comment }
        XCTAssertEqual(commentRanges.count, 0)
    }

    // MARK: - FoldRangeDetector: Import folding

    func testDetectImportFolding() {
        let code = """
        import Foundation
        import AppKit
        import SwiftUI

        class Foo {}
        """
        let ranges = FoldRangeDetector.detectRanges(in: code, language: "swift")
        let importRanges = ranges.filter { $0.kind == .imports }
        XCTAssertEqual(importRanges.count, 1)
        XCTAssertEqual(importRanges[0].startLine, 0)
        XCTAssertEqual(importRanges[0].endLine, 2)
    }

    func testTwoImportsNotFolded() {
        let code = """
        import Foundation
        import AppKit

        class Foo {}
        """
        let ranges = FoldRangeDetector.detectRanges(in: code, language: "swift")
        let importRanges = ranges.filter { $0.kind == .imports }
        XCTAssertEqual(importRanges.count, 0)
    }

    // MARK: - FoldRangeDetector: Indentation folding

    func testDetectPythonIndentFolding() {
        let code = """
        def hello():
            print("hi")
            print("bye")
        x = 1
        """
        let ranges = FoldRangeDetector.detectRanges(in: code, language: "python")
        let indentRanges = ranges.filter { $0.kind == .indentation }
        XCTAssertEqual(indentRanges.count, 1)
        XCTAssertEqual(indentRanges[0].startLine, 0)
        XCTAssertEqual(indentRanges[0].endLine, 2)
    }

    // MARK: - FoldRangeDetector: Markdown heading folding

    func testDetectMarkdownHeadingFolding() {
        let markdown = """
        # Title
        Intro

        ## Section
        Body
        More body

        ## Another
        Tail
        """

        let ranges = FoldRangeDetector.detectRanges(in: markdown, language: "markdown")
        let headingRanges = ranges.filter { $0.kind == .heading }

        XCTAssertEqual(headingRanges.count, 3)
        XCTAssertTrue(headingRanges.contains(where: { $0.startLine == 0 && $0.endLine == 8 }))
        XCTAssertTrue(headingRanges.contains(where: { $0.startLine == 3 && $0.endLine == 5 }))
        XCTAssertTrue(headingRanges.contains(where: { $0.startLine == 7 && $0.endLine == 8 }))
    }

    func testMarkdownHeadingsInsideFencedCodeBlockAreIgnored() {
        let markdown = """
        # Title
        Intro

        ```ts
        # not-a-heading
        ## also-not-a-heading
        ```

        ## Real Section
        Tail
        """

        let ranges = FoldRangeDetector.detectRanges(in: markdown, language: "md")
        let headingRanges = ranges.filter { $0.kind == .heading }

        XCTAssertEqual(headingRanges.count, 2)
        XCTAssertTrue(headingRanges.contains(where: { $0.startLine == 0 && $0.endLine == 9 }))
        XCTAssertTrue(headingRanges.contains(where: { $0.startLine == 8 && $0.endLine == 9 }))
        XCTAssertFalse(headingRanges.contains(where: { $0.startLine == 4 || $0.startLine == 5 }))
    }

    // MARK: - Single-line ranges filtered out

    func testSingleLineBracesNotFolded() {
        let code = """
        let x = { 1 }
        """
        let ranges = FoldRangeDetector.detectRanges(in: code, language: "swift")
        XCTAssertEqual(ranges.count, 0)
    }

    // MARK: - Empty/unknown language

    func testEmptyLanguageFallsThroughToBraces() {
        let code = """
        function foo() {
            return 1;
        }
        """
        let ranges = FoldRangeDetector.detectRanges(in: code, language: "")
        let braceRanges = ranges.filter { $0.kind == .braces }
        XCTAssertEqual(braceRanges.count, 1)
    }
}
