import Foundation

/// Geometry utilities and point simplification for shape recognition.
public enum PointGeometry {

    /// Euclidean distance between two points.
    public static func distance(_ a: CanvasPoint, _ b: CanvasPoint) -> CanvasFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        return sqrt(dx * dx + dy * dy)
    }

    /// Total path length of a polyline.
    public static func pathLength(_ points: [CanvasPoint]) -> CanvasFloat {
        guard points.count > 1 else { return 0 }
        var total: CanvasFloat = 0
        for i in 1..<points.count {
            total += distance(points[i - 1], points[i])
        }
        return total
    }

    /// Signed area using the shoelace formula.
    public static func shoelaceArea(_ points: [CanvasPoint]) -> CanvasFloat {
        guard points.count > 2 else { return 0 }
        var area: CanvasFloat = 0
        let n = points.count
        for i in 0..<n {
            let j = (i + 1) % n
            area += points[i].x * points[j].y
            area -= points[j].x * points[i].y
        }
        return area / 2
    }

    /// Bounding box of a set of points.
    public static func boundingBox(_ points: [CanvasPoint]) -> CanvasRect {
        guard let first = points.first else { return .zero }
        var minX = first.x, maxX = first.x
        var minY = first.y, maxY = first.y
        for p in points.dropFirst() {
            minX = min(minX, p.x)
            maxX = max(maxX, p.x)
            minY = min(minY, p.y)
            maxY = max(maxY, p.y)
        }
        return CanvasRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Perpendicular distance from a point to a line segment.
    public static func perpendicularDistance(
        point: CanvasPoint,
        lineStart: CanvasPoint,
        lineEnd: CanvasPoint
    ) -> CanvasFloat {
        let dx = lineEnd.x - lineStart.x
        let dy = lineEnd.y - lineStart.y
        let lengthSq = dx * dx + dy * dy
        if lengthSq == 0 { return distance(point, lineStart) }
        let num = abs(dy * point.x - dx * point.y + lineEnd.x * lineStart.y
                      - lineEnd.y * lineStart.x)
        return num / sqrt(lengthSq)
    }

    /// Angle (in radians) at point B in the triangle A-B-C.
    public static func angle(a: CanvasPoint, b: CanvasPoint, c: CanvasPoint) -> CanvasFloat {
        let v1 = CanvasPoint(x: a.x - b.x, y: a.y - b.y)
        let v2 = CanvasPoint(x: c.x - b.x, y: c.y - b.y)
        let dot = v1.x * v2.x + v1.y * v2.y
        let cross = v1.x * v2.y - v1.y * v2.x
        return atan2(cross, dot)
    }

    // MARK: - Ramer-Douglas-Peucker simplification

    /// Simplify a polyline using the Ramer-Douglas-Peucker algorithm.
    public static func simplify(_ points: [CanvasPoint], epsilon: CanvasFloat) -> [CanvasPoint] {
        guard points.count > 2 else { return points }
        return rdp(points, epsilon: epsilon)
    }

    private static func rdp(_ points: [CanvasPoint], epsilon: CanvasFloat) -> [CanvasPoint] {
        guard points.count > 2 else { return points }

        var maxDist: CanvasFloat = 0
        var maxIdx = 0
        let first = points[0]
        let last = points[points.count - 1]

        for i in 1..<(points.count - 1) {
            let d = perpendicularDistance(point: points[i], lineStart: first, lineEnd: last)
            if d > maxDist {
                maxDist = d
                maxIdx = i
            }
        }

        if maxDist > epsilon {
            let left = rdp(Array(points[0...maxIdx]), epsilon: epsilon)
            let right = rdp(Array(points[maxIdx...]), epsilon: epsilon)
            return left.dropLast() + right
        }

        return [first, last]
    }

    // MARK: - Corner detection

    /// Detect corners in a polyline by finding points where the angle is sharp.
    public static func detectCorners(
        _ points: [CanvasPoint],
        angleThreshold: CanvasFloat = .pi * 40 / 180
    ) -> [CanvasPoint] {
        guard points.count > 2 else { return [] }
        var corners: [CanvasPoint] = []
        for i in 1..<(points.count - 1) {
            let ang = abs(angle(a: points[i - 1], b: points[i], c: points[i + 1]))
            if ang < (.pi - angleThreshold) {
                corners.append(points[i])
            }
        }
        return corners
    }
}
