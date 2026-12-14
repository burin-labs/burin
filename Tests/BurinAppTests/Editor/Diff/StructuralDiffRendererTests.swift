import SwiftUI
import XCTest
@testable import BurinApp

@MainActor
final class StructuralDiffRendererTests: XCTestCase {

    // MARK: - Language derivation

    func testLanguageFromPath() {
        XCTAssertEqual(DiffSyntaxRenderer.language(forPath: "src/Foo.swift"), "swift")
        XCTAssertEqual(DiffSyntaxRenderer.language(forPath: "a/b/c.PY"), "py")
        XCTAssertEqual(DiffSyntaxRenderer.language(forPath: "Makefile"), "")
        XCTAssertEqual(DiffSyntaxRenderer.language(forPath: ""), "")
    }

    func testHasGrammarForKnownLanguage() {
        XCTAssertTrue(DiffSyntaxRenderer.hasGrammar(for: "swift"))
    }

    func testHasGrammarFalseForUnknownAndEmpty() {
        XCTAssertFalse(DiffSyntaxRenderer.hasGrammar(for: ""))
        XCTAssertFalse(DiffSyntaxRenderer.hasGrammar(for: "no-such-language-ext"))
    }

    // MARK: - Word splitting

    func testSplitWordsKeepsSeparators() {
        let tokens = DiffSyntaxRenderer.splitWords("let x = 1")
        // "let", " ", "x", " ", "=", " ", "1" — exact reconstruction
        XCTAssertEqual(tokens.joined(), "let x = 1")
        XCTAssertTrue(tokens.contains("let"))
        XCTAssertTrue(tokens.contains("x"))
        XCTAssertTrue(tokens.contains("1"))
    }

    func testSplitWordsEmpty() {
        XCTAssertTrue(DiffSyntaxRenderer.splitWords("").isEmpty)
    }

    func testSplitWordsUnderscoreIsWordChar() {
        let tokens = DiffSyntaxRenderer.splitWords("foo_bar")
        XCTAssertEqual(tokens, ["foo_bar"])
    }

    // MARK: - Word-level intra-line diff

    func testWordSpansReconstructEachSide() {
        let old = "let value = computeOld()"
        let new = "let value = computeNew()"

        let delSpans = DiffSyntaxRenderer.wordSpans(oldLine: old, newLine: new, side: .deletion)
        XCTAssertEqual(delSpans.map(\.text).joined(), old, "deletion side must reconstruct old line exactly")

        let addSpans = DiffSyntaxRenderer.wordSpans(oldLine: old, newLine: new, side: .addition)
        XCTAssertEqual(addSpans.map(\.text).joined(), new, "addition side must reconstruct new line exactly")
    }

    func testWordSpansFlagOnlyChangedSpans() {
        let old = "let value = computeOld()"
        let new = "let value = computeNew()"

        let addSpans = DiffSyntaxRenderer.wordSpans(oldLine: old, newLine: new, side: .addition)
        // The shared prefix "let value = compute" / "()" should be unchanged;
        // only the differing identifier piece is flagged changed.
        let changedText = addSpans.filter(\.changed).map(\.text).joined()
        XCTAssertTrue(changedText.contains("New"), "changed span should cover the new identifier piece")
        XCTAssertFalse(changedText.contains("value"), "shared 'value' token must not be flagged changed")

        let unchangedText = addSpans.filter { !$0.changed }.map(\.text).joined()
        XCTAssertTrue(unchangedText.contains("let"))
        XCTAssertTrue(unchangedText.contains("value"))
    }

    func testWordSpansIdenticalLinesAllUnchanged() {
        let line = "return total"
        let spans = DiffSyntaxRenderer.wordSpans(oldLine: line, newLine: line, side: .addition)
        XCTAssertEqual(spans.map(\.text).joined(), line)
        XCTAssertTrue(spans.allSatisfy { !$0.changed }, "identical lines have no changed spans")
    }

    // MARK: - Line pairing

    func testPairedIndicesPairsAdjacentDeleteInsert() {
        let lines = [
            DiffLine(type: .context, text: "ctx", oldLineNumber: 1, newLineNumber: 1),
            DiffLine(type: .deletion, text: "old", oldLineNumber: 2, newLineNumber: nil),
            DiffLine(type: .addition, text: "new", oldLineNumber: nil, newLineNumber: 2),
            DiffLine(type: .context, text: "ctx2", oldLineNumber: 3, newLineNumber: 3)
        ]
        let pairs = DiffSyntaxRenderer.pairedIndices(in: lines)
        XCTAssertEqual(pairs[1], 2, "deletion at idx 1 pairs with addition at idx 2")
        XCTAssertEqual(pairs[2], 1, "addition at idx 2 pairs back with deletion at idx 1")
        XCTAssertNil(pairs[0])
        XCTAssertNil(pairs[3])
    }

    func testPairedIndicesUnbalancedBlock() {
        // 2 deletions, 1 addition: only the first deletion pairs.
        let lines = [
            DiffLine(type: .deletion, text: "old1", oldLineNumber: 1, newLineNumber: nil),
            DiffLine(type: .deletion, text: "old2", oldLineNumber: 2, newLineNumber: nil),
            DiffLine(type: .addition, text: "new1", oldLineNumber: nil, newLineNumber: 1)
        ]
        let pairs = DiffSyntaxRenderer.pairedIndices(in: lines)
        XCTAssertEqual(pairs[0], 2)
        XCTAssertEqual(pairs[2], 0)
        XCTAssertNil(pairs[1], "unmatched second deletion has no pair")
    }

    func testPairedIndicesAdditionOnlyHasNoPairs() {
        let lines = [
            DiffLine(type: .addition, text: "new1", oldLineNumber: nil, newLineNumber: 1),
            DiffLine(type: .addition, text: "new2", oldLineNumber: nil, newLineNumber: 2)
        ]
        let pairs = DiffSyntaxRenderer.pairedIndices(in: lines)
        XCTAssertTrue(pairs.isEmpty, "pure additions never pair")
    }

    // MARK: - Hunk rendering

    private let colors = ThemeColors.builtIn(pack: .cornflowerGarden, scheme: .dark)

    private func render(_ lines: [DiffLine], path: String) -> [AttributedString] {
        let hunk = DiffHunk(lines: lines, oldStart: 1, newStart: 1)
        return DiffSyntaxRenderer.attributedLines(for: hunk, filePath: path, fontSize: 12, colors: colors) { _ in .green }
    }

    func testRenderedLinesReconstructTheirText() {
        let lines = [
            DiffLine(type: .context, text: "func greet() -> String {", oldLineNumber: 1, newLineNumber: 1),
            DiffLine(type: .deletion, text: "    return \"hi\"", oldLineNumber: 2, newLineNumber: nil),
            DiffLine(type: .addition, text: "    return \"hello\"", oldLineNumber: nil, newLineNumber: 2),
            DiffLine(type: .addition, text: "    // added", oldLineNumber: nil, newLineNumber: 3)
        ]
        for path in ["a.swift", "notes.unknownext"] {
            let rendered = render(lines, path: path)
            XCTAssertEqual(rendered.map { String($0.characters) }, lines.map(\.text), path)
        }
    }

    /// Highlighting each line alone would read this context line as code; the
    /// side's whole text puts it inside the block comment the line above opens.
    func testContextLineInsideAMultiLineCommentIsAComment() throws {
        let lines = [
            DiffLine(type: .context, text: "/* start", oldLineNumber: 1, newLineNumber: 1),
            DiffLine(type: .context, text: "let inside = 1", oldLineNumber: 2, newLineNumber: 2),
            DiffLine(type: .context, text: "*/", oldLineNumber: 3, newLineNumber: 3)
        ]
        let rendered = render(lines, path: "a.swift")
        let comment = Color(nsColor: MultiLanguageHighlighter().colorForTokenType(.comment, colors: colors))
        let letRun = try XCTUnwrap(rendered[1].runs.first)
        XCTAssertEqual(String(rendered[1][letRun.range].characters), "let inside = 1")
        XCTAssertEqual(letRun.foregroundColor, comment)
    }
}
