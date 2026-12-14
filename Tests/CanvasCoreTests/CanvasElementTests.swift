import XCTest
#if canImport(CoreGraphics)
import CoreGraphics
#endif
@testable import CanvasCore
import CollaborationEngine

final class CanvasElementTests: XCTestCase {

    func testShapeFactoryCreatesValidElement() {
        let id = ElementID(counter: 1, site: "test")
        let el = CanvasElement.shape(
            id: id,
            kind: .rectangle,
            frame: CGRect(x: 10, y: 20, width: 100, height: 50),
            timestamp: 1,
            site: "test"
        )
        XCTAssertEqual(el.kind.value, "shape")
        XCTAssertEqual(el.shapeKind.value, "rectangle")
        XCTAssertEqual(el.x.value, 10)
        XCTAssertEqual(el.y.value, 20)
        XCTAssertEqual(el.width.value, 100)
        XCTAssertEqual(el.height.value, 50)
        XCTAssertEqual(el.elementKind, .shape)
        XCTAssertEqual(el.shape, .rectangle)
        XCTAssertFalse(el.isDeleted.value)
    }

    func testArrowFactoryCreatesValidElement() {
        let id = ElementID(counter: 2, site: "test")
        let el = CanvasElement.arrow(
            id: id,
            from: CGPoint(x: 0, y: 0),
            to: CGPoint(x: 100, y: 100),
            timestamp: 1,
            site: "test"
        )
        XCTAssertEqual(el.kind.value, "arrow")
        XCTAssertEqual(el.elementKind, .arrow)
    }

    func testTextFactoryCreatesValidElement() {
        let id = ElementID(counter: 3, site: "test")
        let el = CanvasElement.text(
            id: id,
            position: CGPoint(x: 50, y: 75),
            text: "Hello",
            timestamp: 1,
            site: "test"
        )
        XCTAssertEqual(el.kind.value, "text")
        XCTAssertEqual(el.label.value, "Hello")
    }

    func testElementIDOrdering() {
        let a = ElementID(counter: 1, site: "aaa")
        let b = ElementID(counter: 2, site: "aaa")
        let c = ElementID(counter: 1, site: "zzz")
        XCTAssertTrue(a < b, "Lower counter should be less")
        XCTAssertTrue(a < c, "Same counter, lower site should be less")
    }

    func testDocumentVisibleElements() {
        var doc = CanvasDocumentData(siteId: "test")
        let id1 = ElementID(counter: 1, site: "test")
        let id2 = ElementID(counter: 2, site: "test")

        var el1 = CanvasElement.shape(
            id: id1, kind: .rectangle,
            frame: CGRect(x: 0, y: 0, width: 50, height: 50),
            timestamp: 1, site: "test"
        )
        el1.zIndex = LWWRegister(2, timestamp: 1, site: "test")
        doc.elements[id1.stringKey] = el1

        var el2 = CanvasElement.shape(
            id: id2, kind: .circle,
            frame: CGRect(x: 100, y: 100, width: 30, height: 30),
            timestamp: 2, site: "test"
        )
        el2.zIndex = LWWRegister(1, timestamp: 2, site: "test")
        doc.elements[id2.stringKey] = el2

        let visible = doc.visibleElements
        XCTAssertEqual(visible.count, 2)
        XCTAssertEqual(visible[0].id, id2, "Lower zIndex should come first")
    }
}
