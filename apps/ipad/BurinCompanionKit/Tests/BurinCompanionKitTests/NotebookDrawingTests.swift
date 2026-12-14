import Foundation
import XCTest
@testable import BurinCompanionKit

final class NotebookDrawingTests: XCTestCase {
    /// Latest notebook correction: the head is at Original ink, not Saved turn.
    /// The original fixture remains unchanged; this copy represents revision 2.
    func testCorrectedNotebookDrawingSpeaksLabelsAndReverseArrow() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bytes = try Data(contentsOf: root.appendingPathComponent("testdata/companion/notebook-drawing.json"))
        var drawing = try JSONDecoder().decode(NotebookDrawing.self, from: bytes)
        drawing.diagram.labels[0].text = "Original ink"
        drawing.diagram.labels[1].text = "Saved turn"
        drawing.diagram.connectors[0].arrowheadAtStart = true
        drawing.diagram.connectors[0].arrowheadAtEnd = false
        try drawing.validate()

        XCTAssertEqual(drawing.diagram.accessibilityDescription,
                       "Labels: Original ink, Saved turn. Saved turn points to Original ink.")

        drawing.diagram.connectors[0].arrowheadAtEnd = true
        XCTAssertEqual(drawing.diagram.accessibilityDescription,
                       "Labels: Original ink, Saved turn. Original ink points to Saved turn. Saved turn points to Original ink.")
        drawing.diagram.connectors[0].arrowheadAtStart = false
        drawing.diagram.connectors[0].arrowheadAtEnd = false
        XCTAssertEqual(drawing.diagram.accessibilityDescription, "Labels: Original ink, Saved turn.")
        drawing.diagram.connectors[0].arrowheadAtStart = true
        drawing.diagram.connectors[0].fromShapeID = nil
        XCTAssertEqual(drawing.diagram.accessibilityDescription, "Labels: Original ink, Saved turn.")
    }

    func testModelProducerFixtureDecodesAndRejectsBrokenRelationships() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bytes = try Data(contentsOf: root.appendingPathComponent("testdata/companion/notebook-drawing.json"))
        var drawing = try JSONDecoder().decode(NotebookDrawing.self, from: bytes)
        try drawing.validate()
        XCTAssertEqual(drawing.diagram.connectors.first?.toShapeID, "turn")
        drawing.diagram.connectors[0].toShapeID = "missing"
        XCTAssertThrowsError(try drawing.validate())
    }
}
