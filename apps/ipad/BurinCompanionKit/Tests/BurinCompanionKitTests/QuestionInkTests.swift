import XCTest
@testable import BurinCompanionKit

final class QuestionInkTests: XCTestCase {
    private let boxes = [Rect(x: 24, y: 24, width: 44, height: 44), Rect(x: 24, y: 94, width: 44, height: 44)]
    private func tick(y: Double) -> InkStroke {
        InkStroke(id: "tick-\(y)", points: [.init(x: 30, y: y + 12), .init(x: 40, y: y + 28), .init(x: 60, y: y + 4)])
    }

    func testOnlyAnUnambiguousMarkInTheCurrentNativeBoxSelects() {
        let first = QuestionInk.selection(strokes: [tick(y: 24)], boxes: boxes, multiple: false)
        XCTAssertEqual(first.selected, [0])
        XCTAssertFalse(first.ambiguous)
        let outside = InkStroke(id: "unrelated", points: [.init(x: 90, y: 36), .init(x: 100, y: 52), .init(x: 120, y: 28)])
        XCTAssertTrue(QuestionInk.selection(strokes: [outside], boxes: boxes, multiple: false).selected.isEmpty)
        let both = QuestionInk.selection(strokes: [tick(y: 24), tick(y: 94)], boxes: boxes, multiple: false)
        XCTAssertTrue(both.ambiguous)
        XCTAssertFalse(QuestionInk.selection(strokes: [tick(y: 24), tick(y: 94)], boxes: boxes, multiple: true).ambiguous)
        XCTAssertTrue(QuestionInk.selection(strokes: [], boxes: boxes, multiple: false).selected.isEmpty, "erasing unsent ink reverses selection")
    }

    func testCrossExcludesAndOverlappingOrIncompleteMarksStayPending() {
        let cross = [InkStroke(id: "x1", points: [.init(x: 30, y: 30), .init(x: 60, y: 60)]), InkStroke(id: "x2", points: [.init(x: 30, y: 60), .init(x: 60, y: 30)])]
        let result = QuestionInk.selection(strokes: cross, boxes: boxes, multiple: false)
        XCTAssertEqual(result.excluded, [0])
        XCTAssertTrue(result.selected.isEmpty)
        let incomplete = InkStroke(id: "line", points: [.init(x: 30, y: 30), .init(x: 60, y: 50)])
        XCTAssertTrue(QuestionInk.selection(strokes: [incomplete], boxes: boxes, multiple: false).ambiguous)
        let overlap = InkStroke(id: "overlap", points: [.init(x: 30, y: 30), .init(x: 40, y: 100), .init(x: 60, y: 94)])
        XCTAssertTrue(QuestionInk.selection(strokes: [overlap], boxes: boxes, multiple: false).selected.isEmpty)
    }
}
