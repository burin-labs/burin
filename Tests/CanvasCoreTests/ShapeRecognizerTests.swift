import XCTest
#if canImport(CoreGraphics)
import CoreGraphics
#endif
@testable import CanvasCore

final class ShapeRecognizerTests: XCTestCase {

    // MARK: - Circle detection

    func testRecognizeCircle() {
        let points = generateCirclePoints(
            center: CGPoint(x: 100, y: 100), radius: 50, count: 40
        )
        let result = ShapeRecognizer.recognize(points)
        guard case .shape(let kind, _) = result else {
            XCTFail("Expected shape, got \(String(describing: result))")
            return
        }
        XCTAssertTrue(kind == .circle || kind == .ellipse)
    }

    // MARK: - Rectangle detection

    func testRecognizeRectangle() {
        // Draw a rough rectangle (clockwise)
        let points = generateRectanglePoints(
            rect: CGRect(x: 50, y: 50, width: 150, height: 80), count: 40
        )
        let result = ShapeRecognizer.recognize(points)
        guard case .shape(let kind, _) = result else {
            XCTFail("Expected shape, got \(String(describing: result))")
            return
        }
        XCTAssertTrue(kind == .rectangle || kind == .square)
    }

    // MARK: - Triangle detection

    func testRecognizeTriangle() {
        // Three vertices with segments between
        let v1 = CGPoint(x: 100, y: 20)
        let v2 = CGPoint(x: 180, y: 150)
        let v3 = CGPoint(x: 20, y: 150)
        var points: [CGPoint] = []
        points += interpolate(from: v1, to: v2, steps: 15)
        points += interpolate(from: v2, to: v3, steps: 15)
        points += interpolate(from: v3, to: v1, steps: 15)

        let result = ShapeRecognizer.recognize(points)
        guard case .shape(let kind, _) = result else {
            XCTFail("Expected shape, got \(String(describing: result))")
            return
        }
        XCTAssertEqual(kind, .triangle)
    }

    // MARK: - Arrow detection

    func testRecognizeArrow() {
        var points: [CGPoint] = []
        for i in 0..<20 {
            let t = CGFloat(i) / 19.0
            points.append(CGPoint(x: 10 + t * 200, y: 50))
        }
        let result = ShapeRecognizer.recognize(points)
        guard case .arrow(let start, let end) = result else {
            XCTFail("Expected arrow, got \(String(describing: result))")
            return
        }
        XCTAssertTrue(end.x > start.x)
    }

    // MARK: - Too few points

    func testTooFewPointsReturnsNil() {
        let points = [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 10)]
        XCTAssertNil(ShapeRecognizer.recognize(points))
    }

    // MARK: - Point simplifier

    func testRDPSimplification() {
        // A straight line should simplify to 2 points
        var points: [CGPoint] = []
        for i in 0..<50 {
            points.append(CGPoint(x: CGFloat(i) * 2, y: 0))
        }
        let simplified = PointGeometry.simplify(points, epsilon: 2)
        XCTAssertTrue(simplified.count < points.count)
        XCTAssertTrue(simplified.count <= 3, "Nearly straight line should simplify heavily")
    }

    func testBoundingBox() {
        let points = [
            CGPoint(x: 10, y: 20),
            CGPoint(x: 100, y: 20),
            CGPoint(x: 50, y: 80)
        ]
        let bbox = PointGeometry.boundingBox(points)
        XCTAssertEqual(bbox.minX, 10)
        XCTAssertEqual(bbox.minY, 20)
        XCTAssertEqual(bbox.width, 90)
        XCTAssertEqual(bbox.height, 60)
    }

    // MARK: - Helpers

    private func generateCirclePoints(
        center: CGPoint, radius: CGFloat, count: Int
    ) -> [CGPoint] {
        (0...count).map { i in
            let angle = CGFloat(i) / CGFloat(count) * 2 * .pi
            return CGPoint(
                x: center.x + radius * cos(angle),
                y: center.y + radius * sin(angle)
            )
        }
    }

    private func generateRectanglePoints(
        rect: CGRect, count: Int
    ) -> [CGPoint] {
        let perSide = count / 4
        let corners = [
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.maxY),
            CGPoint(x: rect.minX, y: rect.maxY)
        ]
        var points: [CGPoint] = []
        for i in 0..<4 {
            points += interpolate(from: corners[i], to: corners[(i + 1) % 4], steps: perSide)
        }
        return points
    }

    private func interpolate(
        from: CGPoint, to: CGPoint, steps: Int
    ) -> [CGPoint] {
        (0..<steps).map { i in
            let t = CGFloat(i) / CGFloat(steps)
            return CGPoint(
                x: from.x + (to.x - from.x) * t,
                y: from.y + (to.y - from.y) * t
            )
        }
    }
}
