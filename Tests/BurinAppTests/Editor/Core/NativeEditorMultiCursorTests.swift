import XCTest
@testable import BurinApp

final class NativeEditorMultiCursorTests: XCTestCase {
    func testAddNextOccurrenceSelectsWordThenNextMatch() {
        let text = "foo bar foo"

        let first = NativeEditorSelectionEngine.addNextOccurrence(
            in: text,
            selections: [NSRange(location: 1, length: 0)]
        )
        XCTAssertEqual(first, [NSRange(location: 0, length: 3)])

        let second = NativeEditorSelectionEngine.addNextOccurrence(in: text, selections: first)
        XCTAssertEqual(second, [
            NSRange(location: 0, length: 3),
            NSRange(location: 8, length: 3)
        ])
    }

    func testSkipNextOccurrenceReplacesLastSelectedMatch() {
        let text = "foo foo foo"

        let selections = [
            NSRange(location: 0, length: 3),
            NSRange(location: 4, length: 3)
        ]
        let skipped = NativeEditorSelectionEngine.skipNextOccurrence(in: text, selections: selections)

        XCTAssertEqual(skipped, [
            NSRange(location: 0, length: 3),
            NSRange(location: 8, length: 3)
        ])
    }

    func testSelectAllOccurrencesFindsEveryNonOverlappingMatch() {
        let text = "foo foo food"

        let selections = NativeEditorSelectionEngine.allOccurrences(
            in: text,
            selections: [NSRange(location: 0, length: 3)]
        )

        XCTAssertEqual(selections, [
            NSRange(location: 0, length: 3),
            NSRange(location: 4, length: 3),
            NSRange(location: 8, length: 3)
        ])
    }

    func testAddCaretBelowClampsToShorterAdjacentLine() {
        let text = "abc\nx\n12345"

        let selections = NativeEditorSelectionEngine.addCaretVertically(
            direction: .down,
            in: text,
            selections: [NSRange(location: 2, length: 0)]
        )

        XCTAssertEqual(selections, [
            NSRange(location: 2, length: 0),
            NSRange(location: 5, length: 0)
        ])
    }

    func testToggleCaretAddsAndRemovesOptionClickCaret() {
        let text = "abc\ndef"
        let existing = [
            NSRange(location: 1, length: 0),
            NSRange(location: 5, length: 0)
        ]

        let added = NativeEditorSelectionEngine.togglingCaret(
            at: 7,
            in: text,
            selections: existing
        )
        XCTAssertEqual(added, [
            NSRange(location: 1, length: 0),
            NSRange(location: 5, length: 0),
            NSRange(location: 7, length: 0)
        ])

        let removed = NativeEditorSelectionEngine.togglingCaret(
            at: 5,
            in: text,
            selections: added
        )
        XCTAssertEqual(removed, [
            NSRange(location: 1, length: 0),
            NSRange(location: 7, length: 0)
        ])
    }

    func testToggleCaretKeepsAtLeastOneCaret() {
        let text = "abc"

        let selections = NativeEditorSelectionEngine.togglingCaret(
            at: 1,
            in: text,
            selections: [NSRange(location: 1, length: 0)]
        )

        XCTAssertEqual(selections, [NSRange(location: 1, length: 0)])
    }

    func testColumnSelectionBuildsRectangularRangesAcrossLineLengths() {
        let text = "abcd\nxy\nwxyz"

        let selections = NativeEditorSelectionEngine.columnSelection(
            anchor: 1,
            target: 11,
            in: text
        )

        XCTAssertEqual(selections, [
            NSRange(location: 1, length: 2),
            NSRange(location: 6, length: 1),
            NSRange(location: 9, length: 2)
        ])
    }

    func testMultiCursorTypingProducesOneReplacementTransactionPlan() {
        let text = "a\nb\nc"

        let result = NativeEditorSelectionEngine.replacing(
            text: text,
            selections: [
                NSRange(location: 0, length: 0),
                NSRange(location: 2, length: 0),
                NSRange(location: 4, length: 0)
            ],
            replacements: [">"]
        )

        XCTAssertEqual(result.text, ">a\n>b\n>c")
        XCTAssertEqual(result.selections, [
            NSRange(location: 1, length: 0),
            NSRange(location: 4, length: 0),
            NSRange(location: 7, length: 0)
        ])
    }

    func testColumnPasteCanMapOneLinePerSelection() {
        let text = "a\nb\nc"

        let result = NativeEditorSelectionEngine.replacing(
            text: text,
            selections: [
                NSRange(location: 0, length: 1),
                NSRange(location: 2, length: 1),
                NSRange(location: 4, length: 1)
            ],
            replacements: ["x", "y", "z"]
        )

        XCTAssertEqual(result.text, "x\ny\nz")
        XCTAssertEqual(result.selections, [
            NSRange(location: 1, length: 0),
            NSRange(location: 3, length: 0),
            NSRange(location: 5, length: 0)
        ])
    }

    func testBackwardDeleteRemovesCharacterBeforeEveryCaret() {
        let ranges = NativeEditorSelectionEngine.deletionRanges(
            in: "abc def",
            selections: [
                NSRange(location: 3, length: 0),
                NSRange(location: 7, length: 0)
            ],
            direction: .backward
        )

        XCTAssertEqual(ranges, [
            NSRange(location: 2, length: 1),
            NSRange(location: 6, length: 1)
        ])
    }

    func testSelectionNormalizationCapsRenderedCarets() {
        let ranges = (0..<150).map { NSRange(location: $0, length: 0) }

        let normalized = NativeEditorSelectionEngine.normalizedRanges(ranges, textLength: 200)

        XCTAssertEqual(normalized.count, NativeEditorSelectionEngine.maximumSelectionCount)
    }

    func testSelectionNormalizationDropsOverlappingEditRanges() {
        let normalized = NativeEditorSelectionEngine.normalizedRanges(
            [
                NSRange(location: 4, length: 0),
                NSRange(location: 4, length: 3),
                NSRange(location: 5, length: 0)
            ],
            textLength: 20
        )

        XCTAssertEqual(normalized, [NSRange(location: 4, length: 3)])
    }

    func testAddNextOccurrenceIgnoresNonIdentifierSurrogatePair() {
        let selections = NativeEditorSelectionEngine.addNextOccurrence(
            in: "😀 foo",
            selections: [NSRange(location: 0, length: 0)]
        )

        XCTAssertEqual(selections, [NSRange(location: 0, length: 0)])
    }

    func testAccessibilitySummaryIncludesSelectionCountAndPrimaryPosition() {
        let summary = NativeEditorSelectionEngine.accessibilitySummary(
            in: "abc\ndef",
            selections: [
                NSRange(location: 1, length: 0),
                NSRange(location: 5, length: 1)
            ]
        )

        XCTAssertEqual(summary, "1 caret, 1 selection, primary at line 1, column 2")
    }
}
