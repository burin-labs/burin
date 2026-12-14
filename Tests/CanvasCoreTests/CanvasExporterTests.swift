import XCTest
#if canImport(CoreGraphics)
import CoreGraphics
#endif
@testable import CanvasCore
import CollaborationEngine

final class CanvasExporterTests: XCTestCase {

    private func sampleDocument() -> CanvasDocumentData {
        var doc = CanvasDocumentData(id: "test-doc", name: "Test", siteId: "test")

        let rect = CanvasElement.shape(
            id: ElementID(counter: 1, site: "test"),
            kind: .rectangle,
            frame: CGRect(x: 50, y: 50, width: 120, height: 80),
            color: "blue",
            timestamp: 1,
            site: "test"
        )
        doc.elements[rect.id.stringKey] = rect

        var circle = CanvasElement.shape(
            id: ElementID(counter: 2, site: "test"),
            kind: .circle,
            frame: CGRect(x: 300, y: 50, width: 80, height: 80),
            color: "red",
            timestamp: 2,
            site: "test"
        )
        circle.label = LWWRegister("DB", timestamp: 2, site: "test")
        doc.elements[circle.id.stringKey] = circle

        var arrow = CanvasElement.arrow(
            id: ElementID(counter: 3, site: "test"),
            from: CGPoint(x: 170, y: 90),
            to: CGPoint(x: 300, y: 90),
            timestamp: 3,
            site: "test"
        )
        arrow.arrowSourceId = LWWRegister(rect.id.stringKey, timestamp: 3, site: "test")
        arrow.arrowTargetId = LWWRegister(circle.id.stringKey, timestamp: 3, site: "test")
        doc.elements[arrow.id.stringKey] = arrow

        return doc
    }

    // MARK: - SVG

    func testSVGExportContainsBasicElements() {
        let doc = sampleDocument()
        let svg = CanvasSVGExporter.export(doc)
        XCTAssertTrue(svg.contains("<svg"))
        XCTAssertTrue(svg.contains("</svg>"))
        XCTAssertTrue(svg.contains("<rect"))
        XCTAssertTrue(svg.contains("<circle"))
        XCTAssertTrue(svg.contains("<line"))
    }

    func testSVGExportContainsLabel() {
        let doc = sampleDocument()
        let svg = CanvasSVGExporter.export(doc)
        XCTAssertTrue(svg.contains("DB"))
    }

    func testSVGExportEmptyDocument() {
        let doc = CanvasDocumentData(siteId: "test")
        let svg = CanvasSVGExporter.export(doc)
        XCTAssertTrue(svg.contains("<svg"))
    }

    // MARK: - ASCII

    func testASCIIExportProducesOutput() {
        let doc = sampleDocument()
        let ascii = CanvasASCIIExporter.export(doc)
        XCTAssertFalse(ascii.isEmpty)
        XCTAssertTrue(ascii.contains("+") || ascii.contains("-") || ascii.contains("|"))
    }

    func testASCIIExportEmptyDocument() {
        let doc = CanvasDocumentData(siteId: "test")
        let ascii = CanvasASCIIExporter.export(doc)
        XCTAssertEqual(ascii, "(empty canvas)")
    }

    // MARK: - Mermaid

    func testMermaidExportProducesFlowchart() {
        let doc = sampleDocument()
        let mermaid = CanvasMermaidExporter.export(doc)
        XCTAssertTrue(mermaid.hasPrefix("flowchart TD"))
        XCTAssertTrue(mermaid.contains("N0"))
        XCTAssertTrue(mermaid.contains("N1"))
    }

    func testMermaidExportIncludesArrowConnection() {
        let doc = sampleDocument()
        let mermaid = CanvasMermaidExporter.export(doc)
        XCTAssertTrue(mermaid.contains("-->"))
    }

    func testMermaidExportEmptyDocument() {
        let doc = CanvasDocumentData(siteId: "test")
        let mermaid = CanvasMermaidExporter.export(doc)
        XCTAssertEqual(mermaid, "flowchart TD\n")
    }
}
