import Foundation

/// Result of shape recognition from a freehand stroke.
public enum RecognizedShape: Sendable {
    case shape(ShapeKind, CanvasRect)
    case arrow(CanvasPoint, CanvasPoint)
}

/// Recognizes geometric shapes from freehand point clouds using heuristics.
public enum ShapeRecognizer {

    /// Attempt to recognize a shape from a freehand stroke.
    /// Returns nil if the stroke doesn't match any known shape.
    public static func recognize(_ points: [CanvasPoint]) -> RecognizedShape? {
        guard points.count >= 5 else { return nil }

        let simplified = PointGeometry.simplify(points, epsilon: 4)
        let bbox = PointGeometry.boundingBox(points)
        let maxDim = max(bbox.width, bbox.height)
        guard maxDim > 5 else { return nil }

        let startEndDist = PointGeometry.distance(points[0], points[points.count - 1])
        let isClosed = startEndDist < maxDim * 0.25

        if !isClosed {
            return recognizeOpenStroke(simplified, points: points)
        }

        guard bbox.width > 5 && bbox.height > 5 else { return nil }
        return recognizeClosedStroke(points, bbox: bbox)
    }

    // MARK: - Open strokes

    private static func recognizeOpenStroke(
        _ simplified: [CanvasPoint], points: [CanvasPoint]
    ) -> RecognizedShape? {
        let endpointDist = PointGeometry.distance(points[0], points[points.count - 1])
        let straightness = endpointDist / PointGeometry.pathLength(points)
        if straightness > 0.85 || simplified.count <= 4 {
            return .arrow(points[0], points[points.count - 1])
        }
        return nil
    }

    // MARK: - Closed strokes

    private static func recognizeClosedStroke(_ points: [CanvasPoint], bbox: CanvasRect) -> RecognizedShape? {
        let area = abs(PointGeometry.shoelaceArea(points))
        let perimeter = PointGeometry.pathLength(points)
        let circularity = (4 * .pi * area) / (perimeter * perimeter)
        let aspect = bbox.width / bbox.height
        let corners = detectClosedCorners(points)

        return circleOrEllipse(corners: corners, circularity: circularity, aspect: aspect, bbox: bbox)
            ?? triangle(corners: corners, area: area, bbox: bbox)
            ?? diamond(corners: corners, bbox: bbox)
            ?? rectangleOrSquare(corners: corners, circularity: circularity, aspect: aspect, bbox: bbox)
            ?? cylinder(corners: corners, points: points, bbox: bbox)
            ?? (circularity > 0.3 ? .shape(.rectangle, bbox) : nil)
    }

    // MARK: - Corner detection

    private static func detectClosedCorners(_ points: [CanvasPoint]) -> [CanvasPoint] {
        let coarse = PointGeometry.simplify(points, epsilon: 8)
        var corners = PointGeometry.detectCorners(coarse, angleThreshold: .pi * 35 / 180)
        // Check wrap-around angle at first point (omitted by detectCorners)
        if coarse.count >= 3 {
            let ang = abs(PointGeometry.angle(
                a: coarse[coarse.count - 2], b: coarse[0], c: coarse[1]
            ))
            if ang < (.pi - .pi * 35 / 180) {
                corners.insert(coarse[0], at: 0)
            }
        }
        return corners
    }

    // MARK: - Shape classifiers

    private static func circleOrEllipse(
        corners: [CanvasPoint], circularity: CanvasFloat, aspect: CanvasFloat, bbox: CanvasRect
    ) -> RecognizedShape? {
        guard circularity > 0.75 && corners.count >= 6 else { return nil }
        if aspect > 0.8 && aspect < 1.2 {
            let radius = max(bbox.width, bbox.height) / 2
            let circleRect = CanvasRect(
                x: bbox.midX - radius, y: bbox.midY - radius,
                width: radius * 2, height: radius * 2
            )
            return .shape(.circle, circleRect)
        }
        return .shape(.ellipse, bbox)
    }

    private static func triangle(corners: [CanvasPoint], area: CanvasFloat, bbox: CanvasRect) -> RecognizedShape? {
        guard corners.count >= 2 && corners.count <= 4 else { return nil }
        let areaRatio = Double(area) / Double(bbox.width * bbox.height)
        guard corners.count == 3 || areaRatio < 0.55 else { return nil }
        return .shape(.triangle, bbox)
    }

    private static func diamond(corners: [CanvasPoint], bbox: CanvasRect) -> RecognizedShape? {
        guard corners.count >= 3 && corners.count <= 5 else { return nil }
        let midPoints = [
            CanvasPoint(x: bbox.midX, y: bbox.minY), CanvasPoint(x: bbox.maxX, y: bbox.midY),
            CanvasPoint(x: bbox.midX, y: bbox.maxY), CanvasPoint(x: bbox.minX, y: bbox.midY)
        ]
        let tolerance = max(bbox.width, bbox.height) * 0.25
        let nearMidpoints = corners.allSatisfy { corner in
            midPoints.contains { PointGeometry.distance(corner, $0) < tolerance }
        }
        return nearMidpoints ? .shape(.diamond, bbox) : nil
    }

    private static func rectangleOrSquare(
        corners: [CanvasPoint], circularity: CanvasFloat, aspect: CanvasFloat, bbox: CanvasRect
    ) -> RecognizedShape? {
        guard corners.count >= 3 && corners.count <= 6 && circularity < 0.78 else { return nil }
        if aspect > 0.85 && aspect < 1.15 {
            let side = max(bbox.width, bbox.height)
            let squareRect = CanvasRect(
                x: bbox.midX - side / 2, y: bbox.midY - side / 2, width: side, height: side
            )
            return .shape(.square, squareRect)
        }
        return .shape(.rectangle, bbox)
    }

    private static func cylinder(corners: [CanvasPoint], points: [CanvasPoint], bbox: CanvasRect) -> RecognizedShape? {
        guard corners.count >= 5 && corners.count <= 10 else { return nil }
        let topPts = points.filter { $0.y < bbox.midY }
        let botPts = points.filter { $0.y >= bbox.midY }
        let arcLike = isArcLike(topPts, bbox: bbox) && isArcLike(botPts, bbox: bbox)
        return arcLike ? .shape(.cylinder, bbox) : nil
    }

    private static func isArcLike(_ points: [CanvasPoint], bbox: CanvasRect) -> Bool {
        guard points.count > 3 else { return false }
        let subBbox = PointGeometry.boundingBox(points)
        return subBbox.width > bbox.width * 0.6 && subBbox.height < bbox.height * 0.4
    }
}
