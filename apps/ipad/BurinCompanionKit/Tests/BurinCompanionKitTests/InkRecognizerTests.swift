import XCTest
@testable import BurinCompanionKit

/// Synthesized hand-drawn ink: every case carries the wobble, overshoot,
/// and stroke splits a real Pencil produces, because a recognizer that only
/// sees clean geometry misreads the first real drawing.
final class InkRecognizerTests: XCTestCase {
    /// Overshoot, rounded corners, and jitter push a box's extremes outward
    /// and soften its corners toward an ellipse.
    func testWobblyBoxIsARectangleAtItsDrawnEdges() {
        let box = InkStroke(id: "box", points: Ink.rectangle(x: 100, y: 100, width: 220, height: 120, jitter: 3.5, overshoot: 14))
        let diagram = InkRecognizer.recognize(strokes: [box], text: [])

        XCTAssertEqual(diagram.shapes.map(\.kind), [.rectangle])
        let bounds = diagram.shapes[0].bounds
        XCTAssertEqual(bounds.x, 100, accuracy: 4)
        XCTAssertEqual(bounds.y, 100, accuracy: 4)
        XCTAssertEqual(bounds.width, 220, accuracy: 6)
        XCTAssertEqual(bounds.height, 120, accuracy: 6)
    }

    /// An ellipse and a diamond share a box with a rectangle; only the
    /// outline fit tells them apart.
    func testEllipseAndDiamondAreNotBoxes() {
        let ellipse = InkStroke(id: "e", points: Ink.ellipse(center: Point(x: 200, y: 200), rx: 120, ry: 60, jitter: 3))
        let diamond = InkStroke(id: "d", points: Ink.polygon([
            Point(x: 200, y: 400), Point(x: 300, y: 470), Point(x: 200, y: 540), Point(x: 100, y: 470)
        ], jitter: 3))
        let diagram = InkRecognizer.recognize(strokes: [ellipse, diamond], text: [])

        XCTAssertEqual(diagram.shapes.map(\.kind), [.ellipse, .diamond])
        XCTAssertEqual(diagram.shapes.map(\.strokeIDs), [["e"], ["d"]])
    }

    /// The common Pencil arrow: a shaft that stops short of the target box,
    /// then a separate V for the head.
    func testArrowBetweenBoxesSnapsToBothOutlinesWithItsHead() throws {
        let left = InkStroke(id: "a", points: Ink.rectangle(x: 80, y: 100, width: 160, height: 100, jitter: 2))
        let right = InkStroke(id: "b", points: Ink.rectangle(x: 440, y: 120, width: 160, height: 100, jitter: 2))
        let shaft = InkStroke(id: "shaft", points: Ink.line(from: Point(x: 252, y: 150), to: Point(x: 425, y: 168), jitter: 2))
        let head = InkStroke(id: "head", points: Ink.polyline([Point(x: 408, y: 152), Point(x: 427, y: 168), Point(x: 408, y: 184)]))
        let diagram = InkRecognizer.recognize(strokes: [left, right, shaft, head], text: [])

        XCTAssertEqual(diagram.shapes.count, 2)
        XCTAssertEqual(diagram.unrecognizedStrokeIDs, [])
        let arrow = try XCTUnwrap(diagram.connectors.first)
        XCTAssertEqual(diagram.connectors.count, 1)
        XCTAssertEqual(arrow.fromShapeID, "shape-1")
        XCTAssertEqual(arrow.toShapeID, "shape-2")
        XCTAssertTrue(arrow.arrowheadAtEnd)
        XCTAssertFalse(arrow.arrowheadAtStart)
        XCTAssertEqual(Set(arrow.strokeIDs), ["shaft", "head"])
        // Center to center, ending exactly on each box's edge.
        XCTAssertEqual(arrow.points.first!.x, 240, accuracy: 3)
        XCTAssertEqual(arrow.points.last!.x, 440, accuracy: 3)
    }

    /// Shaft and barbs in one stroke, drawn right to left: the turns at the
    /// tip must read as a head, not as a scribble or an elbow.
    func testSingleStrokeArrowKeepsItsDirection() throws {
        let tip = Point(x: 100, y: 300)
        let stroke = InkStroke(id: "arrow", points: Ink.polyline([
            Point(x: 360, y: 302), tip, Point(x: 122, y: 284), tip, Point(x: 122, y: 316)
        ], jitter: 1.5))
        let diagram = InkRecognizer.recognize(strokes: [stroke], text: [])

        let arrow = try XCTUnwrap(diagram.connectors.first)
        XCTAssertEqual(arrow.points.count, 2)
        XCTAssertTrue(arrow.arrowheadAtEnd)
        XCTAssertFalse(arrow.arrowheadAtStart)
        XCTAssertEqual(arrow.points.last!.x, 100, accuracy: 4)
        // Nearly level free lines come out level.
        XCTAssertEqual(arrow.points.first!.y, arrow.points.last!.y)
    }

    /// A right-angle connector must keep its corner instead of collapsing to
    /// a diagonal or splitting into a shaft and barb.
    func testElbowConnectorKeepsItsCorner() throws {
        let stroke = InkStroke(id: "elbow", points: Ink.polyline([
            Point(x: 100, y: 100), Point(x: 100, y: 260), Point(x: 300, y: 260)
        ], jitter: 2))
        let diagram = InkRecognizer.recognize(strokes: [stroke], text: [])

        let elbow = try XCTUnwrap(diagram.connectors.first)
        XCTAssertEqual(elbow.points.count, 3)
        XCTAssertFalse(elbow.arrowheadAtStart || elbow.arrowheadAtEnd)
    }

    /// Boxes drawn as two or four strokes are still one box.
    func testBoxDrawnInSeveralStrokesIsOneShape() {
        let corners = [Point(x: 100, y: 100), Point(x: 300, y: 100), Point(x: 300, y: 220), Point(x: 100, y: 220)]
        let sides = (0..<4).map { index in
            InkStroke(id: "side\(index)", points: Ink.line(from: corners[index], to: corners[(index + 1) % 4], jitter: 1.5))
        }
        let diagram = InkRecognizer.recognize(strokes: [sides[2], sides[0], sides[3], sides[1]], text: [])

        XCTAssertEqual(diagram.shapes.map(\.kind), [.rectangle])
        XCTAssertEqual(Set(diagram.shapes[0].strokeIDs), ["side0", "side1", "side2", "side3"])
        XCTAssertEqual(diagram.connectors, [])
    }

    /// Seen on the simulator: a U whose pen hooked partway along the top,
    /// closed by a top line that overshoots both corners. No ends meet, yet
    /// it is one box; the arrow drawn into it, whose head touches the top
    /// line, stays an arrow with its head.
    func testBoxClosedByAnOverlappingStrokeIsOneShape() {
        let u = InkStroke(id: "u", points: Ink.polyline([
            Point(x: 300, y: 100), Point(x: 302, y: 180), Point(x: 290, y: 195), Point(x: 160, y: 196),
            Point(x: 148, y: 182), Point(x: 150, y: 100), Point(x: 172, y: 99)
        ], jitter: 1.5))
        let top = InkStroke(id: "top", points: Ink.line(from: Point(x: 142, y: 102), to: Point(x: 306, y: 101), jitter: 1.5))
        let shaft = InkStroke(id: "shaft", points: Ink.line(from: Point(x: 260, y: 20), to: Point(x: 230, y: 94), jitter: 1.5))
        let head = InkStroke(id: "head", points: Ink.polyline([Point(x: 224, y: 80), Point(x: 229, y: 97), Point(x: 243, y: 88)]))
        let diagram = InkRecognizer.recognize(strokes: [u, shaft, head, top], text: [])

        XCTAssertEqual(diagram.shapes.map(\.kind), [.rectangle])
        XCTAssertEqual(Set(diagram.shapes.first?.strokeIDs ?? []), ["u", "top"])
        XCTAssertEqual(diagram.connectors.map { Set($0.strokeIDs) }, [["shaft", "head"]])
        XCTAssertEqual(diagram.connectors.first?.toShapeID, "shape-1")
        XCTAssertEqual(diagram.connectors.first?.arrowheadAtEnd, true)
    }

    /// An open U fits a box outline closely but is a line, not a box.
    func testOpenUIsNotABox() {
        let u = InkStroke(id: "u", points: Ink.polyline([
            Point(x: 150, y: 100), Point(x: 150, y: 200), Point(x: 300, y: 200), Point(x: 300, y: 100)
        ], jitter: 1.5))
        let diagram = InkRecognizer.recognize(strokes: [u], text: [])
        XCTAssertEqual(diagram.shapes, [])
    }

    /// Handwritten letters are short lines and small loops; they belong to
    /// the label Vision read, not to the shapes and lines around them. A
    /// region Vision read off an arrow owns no ink and is not a label.
    func testHandwritingBecomesALabelInsideItsBox() {
        let box = InkStroke(id: "box", points: Ink.rectangle(x: 100, y: 100, width: 240, height: 120, jitter: 2))
        let letters = [
            InkStroke(id: "l1", points: Ink.line(from: Point(x: 160, y: 140), to: Point(x: 168, y: 180), jitter: 1)),
            InkStroke(id: "l2", points: Ink.ellipse(center: Point(x: 190, y: 165), rx: 12, ry: 14, jitter: 1)),
            InkStroke(id: "l3", points: Ink.line(from: Point(x: 215, y: 180), to: Point(x: 230, y: 140), jitter: 1))
        ]
        let arrow = InkStroke(id: "arrow", points: Ink.line(from: Point(x: 360, y: 160), to: Point(x: 520, y: 160), jitter: 1))
        let text = [
            TextRegion(text: "API", bounds: Rect(x: 155, y: 138, width: 80, height: 44), confidence: 0.9),
            TextRegion(text: "->", bounds: Rect(x: 360, y: 150, width: 160, height: 20), confidence: 0.3)
        ]
        let diagram = InkRecognizer.recognize(strokes: [box] + letters + [arrow], text: text)

        XCTAssertEqual(diagram.shapes.map(\.kind), [.rectangle])
        XCTAssertEqual(diagram.labels.map(\.text), ["API"])
        XCTAssertEqual(diagram.labels.first?.shapeID, diagram.shapes.first?.id)
        XCTAssertEqual(Set(diagram.labels.first?.strokeIDs ?? []), ["l1", "l2", "l3"])
        XCTAssertEqual(diagram.connectors.map(\.strokeIDs), [["arrow"]])
        XCTAssertEqual(diagram.connectors.first?.fromShapeID, "shape-1")
    }

    /// An open squiggle is neither a shape nor a connector; it stays visible
    /// as unrecognized ink.
    func testScribbleIsLeftUnrecognized() {
        let points = (0..<80).map { index in
            Point(x: 100 + Double(index) * 4, y: 200 + (index % 2 == 0 ? -30 : 30))
        }
        let diagram = InkRecognizer.recognize(strokes: [InkStroke(id: "zigzag", points: points)], text: [])
        XCTAssertEqual(diagram.unrecognizedStrokeIDs, ["zigzag"])
        XCTAssertEqual(diagram.shapes, [])
        XCTAssertEqual(diagram.connectors, [])
    }
}

/// Deterministic hand-drawn ink.
private enum Ink {
    /// A fixed-seed generator so every run sees the same wobble.
    struct Wobble {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        mutating func next(_ amplitude: Double) -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (Double(state >> 11) / Double(1 << 53) * 2 - 1) * amplitude
        }
    }

    static func polyline(_ corners: [Point], jitter: Double = 0, spacing: Double = 4) -> [Point] {
        var wobble = Wobble()
        var points: [Point] = []
        for (a, b) in zip(corners, corners.dropFirst()) {
            let steps = max(1, Int(a.distance(to: b) / spacing))
            for step in 0..<steps {
                let t = Double(step) / Double(steps)
                points.append(Point(x: a.x + (b.x - a.x) * t + wobble.next(jitter), y: a.y + (b.y - a.y) * t + wobble.next(jitter)))
            }
        }
        points.append(corners.last!)
        return points
    }

    static func line(from a: Point, to b: Point, jitter: Double) -> [Point] {
        polyline([a, b], jitter: jitter)
    }

    static func polygon(_ corners: [Point], jitter: Double) -> [Point] {
        polyline(corners + [corners[0]], jitter: jitter)
    }

    /// Starts mid-top, rounds each corner, and runs past the start.
    static func rectangle(x: Double, y: Double, width: Double, height: Double, jitter: Double, overshoot: Double = 0) -> [Point] {
        let r = 10.0
        var corners = [Point(x: x + width / 2, y: y)]
        corners += [Point(x: x + width - r, y: y), Point(x: x + width, y: y + r)]
        corners += [Point(x: x + width, y: y + height - r), Point(x: x + width - r, y: y + height)]
        corners += [Point(x: x + r, y: y + height), Point(x: x, y: y + height - r)]
        corners += [Point(x: x, y: y + r), Point(x: x + r, y: y)]
        corners += [Point(x: x + width / 2 + overshoot, y: y + 2)]
        return polyline(corners, jitter: jitter)
    }

    static func ellipse(center: Point, rx: Double, ry: Double, jitter: Double) -> [Point] {
        var wobble = Wobble()
        return (0...72).map { step in
            let angle = Double(step) / 72 * 2 * .pi * 1.04
            return Point(x: center.x + rx * cos(angle) + wobble.next(jitter), y: center.y + ry * sin(angle) + wobble.next(jitter))
        }
    }
}
