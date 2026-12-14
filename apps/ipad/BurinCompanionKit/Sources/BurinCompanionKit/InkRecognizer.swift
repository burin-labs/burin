import Foundation

/// One pen stroke as the recognizer sees it: a stable identity and its
/// points in page coordinates, in drawing order.
public struct InkStroke: Sendable, Equatable {
    public var id: String
    public var points: [Point]

    public init(id: String, points: [Point]) {
        self.id = id
        self.points = points
    }
}

/// The structure read from a page of ink: what a clean diagram view draws
/// and what the agent can be told. The ink itself is never changed.
public struct RecognizedDiagram: Codable, Sendable, Equatable {
    public var shapes: [DiagramShape]
    public var connectors: [DiagramConnector]
    public var labels: [DiagramLabel]
    /// Strokes that are no shape, connector, or label; only the page image
    /// carries them.
    public var unrecognizedStrokeIDs: [String]

    /// Spoken diagram content, independent of the view's count summary.
    public var accessibilityDescription: String {
        let namedLabels = labels.map(\.text).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        var sentences: [String] = []
        if !namedLabels.isEmpty {
            sentences.append("Labels: \(namedLabels.joined(separator: ", ")).")
        }

        let namesByShape = Dictionary(grouping: labels.compactMap { label -> (String, String)? in
            guard let id = label.shapeID, !label.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return (id, label.text)
        }, by: { $0.0 }).mapValues { $0.map(\.1).joined(separator: ", ") }
        for connector in connectors {
            guard let from = connector.fromShapeID.flatMap({ namesByShape[$0] }), !from.isEmpty,
                  let to = connector.toShapeID.flatMap({ namesByShape[$0] }), !to.isEmpty else { continue }
            if connector.arrowheadAtEnd { sentences.append("\(from) points to \(to).") }
            if connector.arrowheadAtStart { sentences.append("\(to) points to \(from).") }
        }
        return sentences.joined(separator: " ")
    }

    public init(shapes: [DiagramShape], connectors: [DiagramConnector], labels: [DiagramLabel], unrecognizedStrokeIDs: [String]) {
        self.shapes = shapes
        self.connectors = connectors
        self.labels = labels
        self.unrecognizedStrokeIDs = unrecognizedStrokeIDs
    }
}

public struct DiagramShape: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable { case rectangle, ellipse, diamond }

    public var id: String
    public var kind: Kind
    public var bounds: Rect
    public var strokeIDs: [String]

    public init(id: String, kind: Kind, bounds: Rect, strokeIDs: [String]) {
        self.id = id
        self.kind = kind
        self.bounds = bounds
        self.strokeIDs = strokeIDs
    }
}

/// A line or arrow. `points` is the cleaned path, already ending on the
/// outline of any shape it is attached to.
public struct DiagramConnector: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var fromShapeID: String?
    public var toShapeID: String?
    public var points: [Point]
    public var arrowheadAtStart: Bool
    public var arrowheadAtEnd: Bool
    public var strokeIDs: [String]

    public init(id: String, fromShapeID: String?, toShapeID: String?, points: [Point], arrowheadAtStart: Bool, arrowheadAtEnd: Bool, strokeIDs: [String]) {
        self.id = id
        self.fromShapeID = fromShapeID
        self.toShapeID = toShapeID
        self.points = points
        self.arrowheadAtStart = arrowheadAtStart
        self.arrowheadAtEnd = arrowheadAtEnd
        self.strokeIDs = strokeIDs
    }
}

/// Recognized handwriting, attached to the shape it sits in or the
/// connector it sits beside.
public struct DiagramLabel: Codable, Sendable, Equatable {
    public var text: String
    public var bounds: Rect
    public var shapeID: String?
    public var connectorID: String?
    public var strokeIDs: [String]

    public init(text: String, bounds: Rect, shapeID: String?, connectorID: String?, strokeIDs: [String]) {
        self.text = text
        self.bounds = bounds
        self.shapeID = shapeID
        self.connectorID = connectorID
        self.strokeIDs = strokeIDs
    }
}

/// Reads boxes, ellipses, diamonds, lines, arrows, and labels out of
/// freehand ink by geometric fitting. Pure and deterministic: the same ink
/// always yields the same diagram, with ids ordered top-left to bottom-right.
public enum InkRecognizer {
    public static func recognize(strokes: [InkStroke], text: [TextRegion]) -> RecognizedDiagram {
        var pending = strokes.map(Ink.init).filter { $0.raw.count >= 2 }

        // Handwriting first, so letters never read as tiny boxes or lines.
        var labels: [(region: TextRegion, strokeIDs: [String])] = text.map { ($0, []) }
        pending.removeAll { ink in
            guard let index = labelIndex(of: ink, in: text) else { return false }
            labels[index].strokeIDs.append(ink.id)
            return true
        }

        var shapes: [(fit: ShapeFit, strokeIDs: [String])] = []
        pending.removeAll { ink in
            guard let fit = fitShape(ink.resampled) else { return false }
            shapes.append((fit, [ink.id]))
            return true
        }
        shapes += groupedShapes(&pending)

        // Longest first: a shaft is in place before the short V that is its
        // head, and a head between two lines goes to the longer one.
        var connectors: [ConnectorDraft] = []
        var claimed = Set<String>()
        for ink in pending.sorted(by: { pathLength($0.raw) > pathLength($1.raw) }) {
            if let index = connectors.indices.first(where: { arrowheadEnd(ink, for: connectors[$0]) != nil }) {
                if arrowheadEnd(ink, for: connectors[index]) == .start { connectors[index].headAtStart = true } else { connectors[index].headAtEnd = true }
                connectors[index].strokeIDs.append(ink.id)
            } else if let draft = connectorDraft(ink) {
                connectors.append(draft)
            } else {
                continue
            }
            claimed.insert(ink.id)
        }
        pending.removeAll { claimed.contains($0.id) }

        let orderedShapes = shapes.sorted { readingOrder($0.fit.bounds, $1.fit.bounds) }
        let diagramShapes = orderedShapes.enumerated().map { index, shape in
            DiagramShape(id: "shape-\(index + 1)", kind: shape.fit.kind, bounds: shape.fit.bounds.rect, strokeIDs: shape.strokeIDs)
        }
        let diagramConnectors = connectors
            .map { attach($0, to: diagramShapes) }
            .sorted { readingOrder(Box(points: $0.points), Box(points: $1.points)) }
            .enumerated()
            .map { index, connector in
                var connector = connector
                connector.id = "connector-\(index + 1)"
                return connector
            }

        // A region that claimed no ink was Vision reading a shape or an
        // arrow as a glyph, not a label.
        let diagramLabels = labels.filter { !$0.strokeIDs.isEmpty }.map { region, strokeIDs in
            let box = Box(region.bounds)
            let shape = diagramShapes
                .filter { Box($0.bounds).contains(box.center) }
                .min { Box($0.bounds).area < Box($1.bounds).area }
            let connector = shape == nil ? nearestConnector(to: box, in: diagramConnectors) : nil
            return DiagramLabel(text: region.text, bounds: region.bounds, shapeID: shape?.id, connectorID: connector?.id, strokeIDs: strokeIDs)
        }

        return RecognizedDiagram(
            shapes: diagramShapes,
            connectors: diagramConnectors,
            labels: diagramLabels,
            unrecognizedStrokeIDs: pending.map(\.id)
        )
    }

    // MARK: Tolerances, in points at the page's own scale

    /// A shape smaller than this is a letter or an arrowhead.
    static let minShapeSpan = 36.0
    static let minShapeSide = 16.0
    /// Mean distance from the ink to the fitted outline, as a fraction of the
    /// shape's shorter side.
    static let maxShapeError = 0.09
    static let minConnectorLength = 30.0
    /// A turn sharper than this splits a stroke into shaft and barbs.
    static let barbTurnDegrees = 110.0

    // MARK: Labels

    /// The text region whose ink this stroke is: mostly inside it, no taller
    /// than handwriting at that size, and not a long straight line, which
    /// Vision sometimes reads as a dash or an arrow glyph.
    private static func labelIndex(of ink: Ink, in text: [TextRegion]) -> Int? {
        for (index, region) in text.enumerated() {
            let box = Box(region.bounds).inset(by: -max(6, region.bounds.height * 0.25))
            guard ink.bounds.height <= region.bounds.height * 1.6, ink.bounds.width <= box.width,
                  Double(ink.resampled.filter(box.contains).count) >= Double(ink.resampled.count) * 0.6 else { continue }
            if let line = connectorDraft(ink), line.points.count == 2, line.length > 2 * region.bounds.height { continue }
            return index
        }
        return nil
    }

    private static func nearestConnector(to box: Box, in connectors: [DiagramConnector]) -> DiagramConnector? {
        let reach = max(30, box.height * 1.5)
        return connectors
            .map { connector in (connector, polylineDistance(box.center, connector.points)) }
            .filter { $0.1 <= reach }
            .min { $0.1 < $1.1 }?.0
    }

    // MARK: Shapes

    struct ShapeFit {
        var kind: DiagramShape.Kind
        var bounds: Box
        var error: Double
    }

    /// Fits a rectangle, an ellipse, and a diamond to evenly spaced ink and
    /// keeps the closest, if it is close enough to be intended and the ink
    /// runs all the way around it.
    static func fitShape(_ points: [Point]) -> ShapeFit? {
        guard points.count >= 8 else { return nil }
        let box = Box(points: points)
        guard max(box.width, box.height) >= minShapeSpan, min(box.width, box.height) >= minShapeSide else { return nil }

        let side = min(box.width, box.height)
        let rectangle = refinedRectangle(points, in: box)
        let fits = [
            ShapeFit(kind: .rectangle, bounds: rectangle, error: mean(points) { rectangle.outlineDistance($0) } / side),
            ShapeFit(kind: .ellipse, bounds: box, error: mean(points) { box.ellipseDistance($0) } / side),
            ShapeFit(kind: .diamond, bounds: box, error: mean(points) { box.diamondDistance($0) } / side)
        ]
        guard let best = fits.min(by: { $0.error < $1.error }), best.error <= maxShapeError,
              coversOutline(best, points) else { return nil }
        return best
    }

    /// Closed means ink near every part of the outline. An open C or U fits
    /// the same outline but leaves a stretch of it bare.
    private static func coversOutline(_ fit: ShapeFit, _ points: [Point]) -> Bool {
        let reach = max(8, 0.15 * min(fit.bounds.width, fit.bounds.height))
        let center = fit.bounds.center
        let samples = 36
        let bare = (0..<samples).filter { step in
            let angle = Double(step) / Double(samples) * 2 * .pi
            let target = fit.bounds.outlinePoint(toward: Point(x: center.x + cos(angle), y: center.y + sin(angle)), kind: fit.kind)
            return !points.contains { $0.distance(to: target) <= reach }
        }
        return bare.count <= 1
    }

    /// A hand-drawn box's extreme points overshoot its edges; each edge sits
    /// at the median of the points nearest it instead.
    private static func refinedRectangle(_ points: [Point], in box: Box) -> Box {
        var left: [Double] = [], right: [Double] = [], top: [Double] = [], bottom: [Double] = []
        for point in points {
            let distances = [point.x - box.minX, box.maxX - point.x, point.y - box.minY, box.maxY - point.y]
            switch distances.firstIndex(of: distances.min()!)! {
            case 0: left.append(point.x)
            case 1: right.append(point.x)
            case 2: top.append(point.y)
            default: bottom.append(point.y)
            }
        }
        let minX = median(left) ?? box.minX, maxX = median(right) ?? box.maxX
        let minY = median(top) ?? box.minY, maxY = median(bottom) ?? box.maxY
        guard maxX > minX, maxY > minY else { return box }
        return Box(minX: minX, minY: minY, maxX: maxX, maxY: maxY)
    }

    /// People often draw a box in two to four strokes, and rarely join them
    /// end to end. Strokes that touch form a group; within it, the largest
    /// set of strokes that fits a shape becomes one, so an arrow drawn into
    /// the box stays an arrow.
    private static func groupedShapes(_ pending: inout [Ink]) -> [(fit: ShapeFit, strokeIDs: [String])] {
        var found: [(fit: ShapeFit, strokeIDs: [String])] = []
        for group in touchingGroups(pending.filter { $0.bounds.span >= minShapeSide }) where group.count >= 2 {
            let members = Array(group.prefix(6))
            let subsets = (1..<(1 << members.count))
                .map { mask in members.indices.filter { mask & (1 << $0) != 0 } }
                .filter { $0.count >= 2 }
                .sorted { $0.count > $1.count }
            var free = Set(members.indices)
            for subset in subsets where subset.allSatisfy(free.contains) {
                guard let fit = fitShape(evenlySpaced(subset.map { members[$0].raw })),
                      subset.allSatisfy({ member in
                          belongs(members[member], to: fit, others: subset.filter { $0 != member }.map { members[$0].raw })
                      }) else { continue }
                found.append((fit, subset.map { members[$0].id }))
                free.subtract(subset)
            }
        }
        let used = Set(found.flatMap(\.strokeIDs))
        pending.removeAll { used.contains($0.id) }
        return found
    }

    /// Each stroke of a shape runs along its outline on its own, and either
    /// closes a gap the others leave or traces a real stretch of it. An
    /// arrowhead touching the outline does neither, even when the group's
    /// fit as a whole stays close.
    private static func belongs(_ ink: Ink, to fit: ShapeFit, others: [[Point]]) -> Bool {
        let side = min(fit.bounds.width, fit.bounds.height)
        guard mean(ink.resampled, { fit.bounds.outlineDistance($0, kind: fit.kind) }) <= 1.5 * maxShapeError * side else { return false }
        let perimeter = 2 * (fit.bounds.width + fit.bounds.height)
        return pathLength(ink.raw) >= 0.15 * perimeter || !coversOutline(fit, evenlySpaced(others))
    }

    /// Strokes linked by an end of one lying on or near the other.
    private static func touchingGroups(_ inks: [Ink]) -> [[Ink]] {
        func touches(_ a: Ink, _ b: Ink) -> Bool {
            let reach = max(14, 0.1 * max(a.bounds.span, b.bounds.span))
            let ends = [a.raw.first!, a.raw.last!, b.raw.first!, b.raw.last!]
            return ends[0...1].contains { end in b.resampled.contains { $0.distance(to: end) <= reach } }
                || ends[2...3].contains { end in a.resampled.contains { $0.distance(to: end) <= reach } }
        }
        var groupOf = Array(inks.indices)
        func root(_ index: Int) -> Int { groupOf[index] == index ? index : root(groupOf[index]) }
        for i in inks.indices {
            for j in inks.indices where j > i && touches(inks[i], inks[j]) {
                groupOf[root(j)] = root(i)
            }
        }
        return Dictionary(grouping: inks.indices, by: root).values
            .sorted { $0.min()! < $1.min()! }
            .map { $0.map { inks[$0] } }
    }

    /// Several strokes sampled at one spacing, so a short stroke weighs no
    /// more in a fit than its length.
    private static func evenlySpaced(_ strokes: [[Point]]) -> [Point] {
        let step = max(strokes.reduce(0) { $0 + pathLength($1) } / 128, 1)
        return strokes.flatMap { resample($0, count: max(2, Int(pathLength($0) / step) + 1)) }
    }

    // MARK: Connectors

    struct ConnectorDraft {
        var points: [Point]
        var headAtStart: Bool
        var headAtEnd: Bool
        var strokeIDs: [String]
        var length: Double { pathLength(points) }
    }

    /// A line, curve, or elbow, with barbs drawn in the same stroke split off
    /// as arrowheads.
    static func connectorDraft(_ ink: Ink) -> ConnectorDraft? {
        let points = ink.resampled
        // A loop that fit no shape is not a line either.
        guard let first = points.first, let last = points.last,
              first.distance(to: last) > 0.2 * pathLength(points) else { return nil }
        let pieces = split(points, atTurnsSharperThan: barbTurnDegrees)
        guard let shaftIndex = pieces.indices.max(by: { pathLength(pieces[$0]) < pathLength(pieces[$1]) }) else { return nil }
        let shaft = pieces[shaftIndex]
        let shaftLength = pathLength(shaft)
        guard shaftLength >= minConnectorLength else { return nil }
        // Anything beside the shaft must be short enough to be a barb.
        let before = pieces[..<shaftIndex].reduce(0) { $0 + pathLength($1) }
        let after = pieces[(shaftIndex + 1)...].reduce(0) { $0 + pathLength($1) }
        guard before <= 0.8 * shaftLength, after <= 0.8 * shaftLength else { return nil }
        let path = simplify(shaft)
        // A scribble is not a connector.
        guard path.count <= 5 else { return nil }
        return ConnectorDraft(points: path, headAtStart: before > 0, headAtEnd: after > 0, strokeIDs: [ink.id])
    }

    enum End { case start, end }

    /// A short stroke whose point nearest the connector touches one of its
    /// ends is that end's arrowhead.
    private static func arrowheadEnd(_ ink: Ink, for connector: ConnectorDraft) -> End? {
        let span = ink.bounds.span
        guard span <= min(80, max(48, 0.35 * connector.length)), let start = connector.points.first, let end = connector.points.last else { return nil }
        let reach = max(16, 0.4 * span)
        let toStart = ink.resampled.map { $0.distance(to: start) }.min() ?? .infinity
        let toEnd = ink.resampled.map { $0.distance(to: end) }.min() ?? .infinity
        guard min(toStart, toEnd) <= reach else { return nil }
        return toStart < toEnd ? .start : .end
    }

    /// Binds each end to the shape it starts or stops near and redraws the
    /// line between the shapes' outlines.
    private static func attach(_ draft: ConnectorDraft, to shapes: [DiagramShape]) -> DiagramConnector {
        var points = draft.points
        let from = shape(near: points.first!, in: shapes)
        let to = shape(near: points.last!, in: shapes)
        if points.count == 2 {
            if let from, let to, from.id != to.id {
                let a = Box(from.bounds), b = Box(to.bounds)
                points = [a.outlinePoint(toward: b.center, kind: from.kind), b.outlinePoint(toward: a.center, kind: to.kind)]
            } else {
                if let from { points[0] = Box(from.bounds).outlinePoint(toward: points[1], kind: from.kind) }
                if let to { points[1] = Box(to.bounds).outlinePoint(toward: points[0], kind: to.kind) }
                if from == nil, to == nil { points = squared(points) }
            }
        } else {
            if let from { points[0] = Box(from.bounds).outlinePoint(toward: points[1], kind: from.kind) }
            if let to { points[points.count - 1] = Box(to.bounds).outlinePoint(toward: points[points.count - 2], kind: to.kind) }
        }
        return DiagramConnector(
            id: "", fromShapeID: from?.id, toShapeID: to?.id, points: points,
            arrowheadAtStart: draft.headAtStart, arrowheadAtEnd: draft.headAtEnd, strokeIDs: draft.strokeIDs
        )
    }

    /// The shape an end is inside or within reach of its outline, nearest first.
    private static func shape(near point: Point, in shapes: [DiagramShape]) -> DiagramShape? {
        shapes
            .map { shape -> (DiagramShape, Double) in
                let box = Box(shape.bounds)
                let reach = max(24, 0.15 * min(box.width, box.height))
                let distance = box.contains(point) ? 0 : box.outlineDistance(point, kind: shape.kind)
                return (shape, distance <= reach ? distance : .infinity)
            }
            .filter { $0.1.isFinite }
            .min { $0.1 == $1.1 ? Box($0.0.bounds).area < Box($1.0.bounds).area : $0.1 < $1.1 }?.0
    }

    /// A free line within a few degrees of level or plumb becomes exactly so.
    private static func squared(_ points: [Point]) -> [Point] {
        let start = points[0], end = points[1]
        let angle = abs(atan2(end.y - start.y, end.x - start.x)) * 180 / .pi
        if angle < 6 || angle > 174 {
            let y = (start.y + end.y) / 2
            return [Point(x: start.x, y: y), Point(x: end.x, y: y)]
        }
        if abs(angle - 90) < 6 {
            let x = (start.x + end.x) / 2
            return [Point(x: x, y: start.y), Point(x: x, y: end.y)]
        }
        return points
    }

    // MARK: Geometry

    struct Ink {
        var id: String
        var raw: [Point]
        var resampled: [Point]
        var bounds: Box

        init(_ stroke: InkStroke) {
            id = stroke.id
            raw = stroke.points
            resampled = stroke.points.count >= 2 ? resample(stroke.points, count: 64) : stroke.points
            bounds = Box(points: stroke.points)
        }
    }

    /// Evenly spaced points along the path, so fits weigh ink by length, not
    /// by how fast the pen moved.
    static func resample(_ points: [Point], count: Int) -> [Point] {
        let total = pathLength(points)
        guard total > 0, count >= 2 else { return points }
        let step = total / Double(count - 1)
        var result = [points[0]]
        var carried = 0.0
        var previous = points[0]
        for point in points.dropFirst() {
            var segment = previous.distance(to: point)
            var from = previous
            while carried + segment >= step, segment > 0 {
                let t = (step - carried) / segment
                let next = Point(x: from.x + (point.x - from.x) * t, y: from.y + (point.y - from.y) * t)
                result.append(next)
                segment -= step - carried
                from = next
                carried = 0
            }
            carried += segment
            previous = point
        }
        if result.count < count { result.append(points[points.count - 1]) }
        return Array(result.prefix(count))
    }

    /// Splits at sharp turns, measured across a few samples so pen jitter
    /// never reads as a corner.
    static func split(_ points: [Point], atTurnsSharperThan degrees: Double) -> [[Point]] {
        let reach = 3
        guard points.count > 2 * reach + 1 else { return [points] }
        var turns: [(index: Int, angle: Double)] = []
        for index in reach..<(points.count - reach) {
            let incoming = points[index] - points[index - reach]
            let outgoing = points[index + reach] - points[index]
            turns.append((index, incoming.angle(to: outgoing)))
        }
        // One cut per turn: the sharpest sample of each run above the limit.
        var cuts: [Int] = []
        var run: [(index: Int, angle: Double)] = []
        for turn in turns + [(points.count, 0)] {
            if turn.angle > degrees {
                run.append(turn)
            } else if let sharpest = run.max(by: { $0.angle < $1.angle }) {
                cuts.append(sharpest.index)
                run = []
            }
        }
        var pieces: [[Point]] = []
        var start = 0
        for cut in cuts {
            pieces.append(Array(points[start...cut]))
            start = cut
        }
        pieces.append(Array(points[start...]))
        return pieces
    }

    /// Ramer–Douglas–Peucker, with a tolerance that grows with the stroke so
    /// a long wobbly line still comes out straight.
    static func simplify(_ points: [Point]) -> [Point] {
        let tolerance = max(4, 0.06 * pathLength(points))
        func reduce(_ slice: ArraySlice<Point>) -> [Point] {
            guard slice.count > 2, let first = slice.first, let last = slice.last else { return Array(slice) }
            var farthest = slice.startIndex
            var distance = 0.0
            for index in slice.indices.dropFirst().dropLast() {
                let d = slice[index].distance(toSegment: first, last)
                if d > distance { distance = d; farthest = index }
            }
            guard distance > tolerance else { return [first, last] }
            return Array(reduce(slice[slice.startIndex...farthest]).dropLast()) + reduce(slice[farthest...])
        }
        return reduce(points[...])
    }

    static func pathLength(_ points: [Point]) -> Double {
        zip(points, points.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) }
    }

    private static func polylineDistance(_ point: Point, _ points: [Point]) -> Double {
        zip(points, points.dropFirst()).map { point.distance(toSegment: $0.0, $0.1) }.min() ?? .infinity
    }

    private static func mean(_ points: [Point], _ value: (Point) -> Double) -> Double {
        points.reduce(0) { $0 + value($1) } / Double(max(points.count, 1))
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        return values.sorted()[values.count / 2]
    }

    /// Top-to-bottom by row, then left-to-right, so ids read like the page.
    private static func readingOrder(_ a: Box, _ b: Box) -> Bool {
        if abs(a.center.y - b.center.y) > min(a.height, b.height, 40) / 2 { return a.center.y < b.center.y }
        return a.center.x < b.center.x
    }
}

/// An axis-aligned box with the outline math each shape kind needs.
struct Box: Equatable {
    var minX, minY, maxX, maxY: Double

    init(minX: Double, minY: Double, maxX: Double, maxY: Double) {
        self.minX = minX; self.minY = minY; self.maxX = maxX; self.maxY = maxY
    }

    init(_ rect: Rect) {
        self.init(minX: rect.x, minY: rect.y, maxX: rect.x + rect.width, maxY: rect.y + rect.height)
    }

    init(points: [Point]) {
        self.init(
            minX: points.map(\.x).min() ?? 0, minY: points.map(\.y).min() ?? 0,
            maxX: points.map(\.x).max() ?? 0, maxY: points.map(\.y).max() ?? 0
        )
    }

    var width: Double { maxX - minX }
    var height: Double { maxY - minY }
    var span: Double { max(width, height) }
    var area: Double { width * height }
    var center: Point { Point(x: (minX + maxX) / 2, y: (minY + maxY) / 2) }
    var rect: Rect { Rect(x: minX, y: minY, width: width, height: height) }

    func inset(by amount: Double) -> Box {
        Box(minX: minX + amount, minY: minY + amount, maxX: maxX - amount, maxY: maxY - amount)
    }

    func contains(_ point: Point) -> Bool {
        point.x >= minX && point.x <= maxX && point.y >= minY && point.y <= maxY
    }

    func outlineDistance(_ point: Point, kind: DiagramShape.Kind = .rectangle) -> Double {
        switch kind {
        case .rectangle:
            if contains(point) { return min(point.x - minX, maxX - point.x, point.y - minY, maxY - point.y) }
            let dx = max(minX - point.x, 0, point.x - maxX)
            let dy = max(minY - point.y, 0, point.y - maxY)
            return (dx * dx + dy * dy).squareRoot()
        case .ellipse: return ellipseDistance(point)
        case .diamond: return diamondDistance(point)
        }
    }

    /// Distance to the inscribed ellipse along the ray from its center.
    func ellipseDistance(_ point: Point) -> Double {
        let rx = max(width / 2, 1), ry = max(height / 2, 1)
        let offset = point - center
        let scale = ((offset.x / rx) * (offset.x / rx) + (offset.y / ry) * (offset.y / ry)).squareRoot()
        guard scale > 0 else { return min(rx, ry) }
        return abs(scale - 1) * offset.length / scale
    }

    func diamondDistance(_ point: Point) -> Double {
        let corners = diamondCorners
        return (0..<4).map { point.distance(toSegment: corners[$0], corners[($0 + 1) % 4]) }.min()!
    }

    var diamondCorners: [Point] {
        let c = center
        return [Point(x: c.x, y: minY), Point(x: maxX, y: c.y), Point(x: c.x, y: maxY), Point(x: minX, y: c.y)]
    }

    /// Where the ray from the center toward `target` leaves the outline.
    func outlinePoint(toward target: Point, kind: DiagramShape.Kind) -> Point {
        let direction = target - center
        let hw = max(width / 2, 0.5), hh = max(height / 2, 0.5)
        guard direction.length > 0 else { return center }
        let dx = abs(direction.x), dy = abs(direction.y)
        let t: Double = switch kind {
        case .rectangle: min(dx > 0 ? hw / dx : .infinity, dy > 0 ? hh / dy : .infinity)
        case .ellipse: 1 / ((dx / hw) * (dx / hw) + (dy / hh) * (dy / hh)).squareRoot()
        case .diamond: 1 / (dx / hw + dy / hh)
        }
        return Point(x: center.x + direction.x * t, y: center.y + direction.y * t)
    }
}

extension Point {
    static func - (lhs: Point, rhs: Point) -> Point { Point(x: lhs.x - rhs.x, y: lhs.y - rhs.y) }

    var length: Double { (x * x + y * y).squareRoot() }

    func distance(to other: Point) -> Double { (self - other).length }

    func distance(toSegment a: Point, _ b: Point) -> Double {
        let ab = b - a
        let lengthSquared = ab.x * ab.x + ab.y * ab.y
        guard lengthSquared > 0 else { return distance(to: a) }
        let t = min(max(((x - a.x) * ab.x + (y - a.y) * ab.y) / lengthSquared, 0), 1)
        return distance(to: Point(x: a.x + ab.x * t, y: a.y + ab.y * t))
    }

    /// Unsigned angle between two directions, in degrees.
    func angle(to other: Point) -> Double {
        guard length > 0, other.length > 0 else { return 0 }
        let cosine = (x * other.x + y * other.y) / (length * other.length)
        return acos(min(max(cosine, -1), 1)) * 180 / .pi
    }
}
