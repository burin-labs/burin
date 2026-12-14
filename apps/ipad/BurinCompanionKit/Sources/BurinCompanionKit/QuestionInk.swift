import Foundation

/// Reads marks only inside authoritative option boxes. OCR and generated
/// illustrations never choose question identity or grant permission.
public enum QuestionInk {
    public struct Selection: Equatable, Sendable {
        public var selected: Set<Int>
        public var excluded: Set<Int>
        public var ambiguous: Bool
    }

    public static func selection(strokes: [InkStroke], boxes: [Rect], multiple: Bool) -> Selection {
        var selected = Set<Int>()
        var excluded = Set<Int>()
        var ambiguous = false
        for (index, box) in boxes.enumerated() {
            let inside = strokes.filter { stroke in
                !stroke.points.isEmpty && stroke.points.allSatisfy {
                    $0.x >= box.x && $0.x <= box.x + box.width && $0.y >= box.y && $0.y <= box.y + box.height
                }
            }
            let ticks = inside.filter(isTick)
            if inside.count == 2, isCross(inside[0], inside[1]) { excluded.insert(index) } else if ticks.count == 1, inside.count == 1 { selected.insert(index) } else if !inside.isEmpty { ambiguous = true }
        }
        if !multiple && selected.count > 1 { ambiguous = true }
        return Selection(selected: selected, excluded: excluded, ambiguous: ambiguous)
    }

    private static func isTick(_ stroke: InkStroke) -> Bool {
        let points = stroke.points
        guard points.count >= 3, let first = points.first, let last = points.last,
              let pivot = points.indices.max(by: { points[$0].y < points[$1].y }),
              pivot > 0, pivot < points.count - 1 else { return false }
        let bend = points[pivot]
        return bend.x - first.x >= 4 && last.x - bend.x >= 6
            && bend.y - first.y >= 4 && bend.y - last.y >= 8
            && zip(points, points.dropFirst()).allSatisfy { $0.x <= $1.x + 2 }
    }

    private static func isCross(_ first: InkStroke, _ second: InkStroke) -> Bool {
        guard let a = first.points.first, let b = first.points.last,
              let c = second.points.first, let d = second.points.last,
              abs(b.x - a.x) >= 8, abs(b.y - a.y) >= 8,
              abs(d.x - c.x) >= 8, abs(d.y - c.y) >= 8 else { return false }
        func side(_ p: Point, _ q: Point, _ r: Point) -> Double { (q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x) }
        return side(a, b, c) * side(a, b, d) < 0 && side(c, d, a) * side(c, d, b) < 0
    }
}
