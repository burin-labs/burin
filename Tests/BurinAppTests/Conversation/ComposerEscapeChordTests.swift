import XCTest
@testable import BurinApp

final class ComposerEscapeChordTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)

    func testStopThenSecondEscapeOpensRewind() {
        var chord = ComposerEscapeChord()
        XCTAssertEqual(chord.press(at: start, isProcessing: true, composerIsEmpty: true), .stopTurn)
        XCTAssertEqual(chord.press(at: start + 0.5, isProcessing: false, composerIsEmpty: true), .openRewind)
        // The chord is spent: a third press starts over.
        XCTAssertEqual(chord.press(at: start + 0.8, isProcessing: false, composerIsEmpty: true), .passThrough)
    }

    func testSlowSecondEscapeOrDraftDoesNotOpenRewind() {
        var chord = ComposerEscapeChord()
        _ = chord.press(at: start, isProcessing: false, composerIsEmpty: true)
        XCTAssertEqual(chord.press(at: start + 1.5, isProcessing: false, composerIsEmpty: true), .passThrough)
        XCTAssertEqual(chord.press(at: start + 1.7, isProcessing: false, composerIsEmpty: false), .passThrough)
    }

    func testEveryEscapeDuringARunStops() {
        var chord = ComposerEscapeChord()
        XCTAssertEqual(chord.press(at: start, isProcessing: true, composerIsEmpty: false), .stopTurn)
        XCTAssertEqual(chord.press(at: start + 0.2, isProcessing: true, composerIsEmpty: false), .stopTurn)
    }
}
