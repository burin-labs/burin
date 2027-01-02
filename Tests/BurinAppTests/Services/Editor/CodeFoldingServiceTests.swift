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

    func testAHeadingHidesItsWholeSectionAndABlockKeepsItsLastLine() {
        XCTAssertEqual(FoldRange(startLine: 2, endLine: 5, kind: .heading).hiddenLines, 3..<6)
        XCTAssertEqual(FoldRange(startLine: 2, endLine: 5, kind: .braces).hiddenLines, 3..<5)
        XCTAssertTrue(FoldRange(startLine: 2, endLine: 3, kind: .braces).hiddenLines.isEmpty)
        XCTAssertTrue(FoldRange(startLine: 2, endLine: 2, kind: .braces).hiddenLines.isEmpty)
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
