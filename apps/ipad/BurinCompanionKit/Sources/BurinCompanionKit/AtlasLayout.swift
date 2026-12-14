import Foundation

/// Lays out one level of an atlas: the children of a focused folder, with
/// every import between their descendants folded onto them. Code that depends
/// on other code sits above it, so the page reads top-down from entry points
/// to foundations. Positions are in points; the caller scales and scrolls.
public struct AtlasLayout: Sendable, Equatable {
    public struct Box: Sendable, Equatable, Identifiable {
        public var id: String
        public var frame: Rect
        /// Rows above this one import it; it imports rows below.
        public var row: Int
        /// The import layer: wrapped rows of one layer share it.
        public var layer: Int
    }

    public struct Line: Sendable, Equatable {
        public var from: String
        public var to: String
        /// Imports folded into this line.
        public var weight: Int
        public var start: Point
        public var end: Point
        /// Part of an import cycle: drawn against the page's direction.
        public var upward: Bool
    }

    public var focus: String
    public var boxes: [Box]
    public var lines: [Line]
    public var size: Rect

    public struct Metrics: Sendable, Equatable {
        public var boxWidth: Double = 176
        public var boxHeight: Double = 72
        public var columnGap: Double = 28
        /// Between import layers, where the lines run.
        public var rowGap: Double = 72
        /// Between wrapped rows of one layer, so a layer reads as one band.
        public var wrapGap: Double = 16
        /// A row wider than this wraps, so a flat folder stays readable.
        public var maxColumns: Int = 5
        public init() {}
    }

    /// The children of `focus` placed in rows, or an empty layout when the
    /// focus has no children.
    public static func layout(_ atlas: Atlas, focus: String, metrics: Metrics = Metrics()) -> AtlasLayout {
        let children = atlas.nodes.filter { $0.parent == focus }.map(\.id).sorted()
        let visible = Set(children)
        let parents = Dictionary(atlas.nodes.map { ($0.id, $0.parent) }, uniquingKeysWith: { first, _ in first })

        // Each node stands in for itself or for the visible ancestor holding it.
        func representative(_ id: String) -> String? {
            var current: String? = id
            var seen = Set<String>()
            while let node = current, seen.insert(node).inserted {
                if visible.contains(node) { return node }
                current = parents[node] ?? nil
            }
            return nil
        }

        var weights: [Pair: Int] = [:]
        for edge in atlas.edges {
            guard let from = representative(edge.from), let to = representative(edge.to), from != to else { continue }
            weights[Pair(from: from, to: to), default: 0] += edge.weight
        }
        let pairs = weights.keys.sorted()
        let upward = cycleEdges(nodes: children, pairs: pairs)
        let rows = rowsByLongestPath(nodes: children, pairs: pairs.filter { !upward.contains($0) })
        let ordered = orderWithinRows(rows: rows, pairs: pairs)
        var wrapped: [[String]] = []
        var wrappedLayer: [Int] = []
        for (layer, row) in ordered.enumerated() {
            for start in stride(from: 0, to: row.count, by: metrics.maxColumns) {
                wrapped.append(Array(row[start..<min(start + metrics.maxColumns, row.count)]))
                wrappedLayer.append(layer)
            }
        }
        var rowTop: [Double] = []
        var top = 0.0
        for index in wrapped.indices {
            if index > 0 {
                top += metrics.boxHeight + (wrappedLayer[index] == wrappedLayer[index - 1] ? metrics.wrapGap : metrics.rowGap)
            }
            rowTop.append(top)
        }

        let widest = wrapped.map(\.count).max() ?? 0
        let pageWidth = Double(widest) * metrics.boxWidth + Double(max(widest - 1, 0)) * metrics.columnGap
        var boxes: [Box] = []
        for (rowIndex, row) in wrapped.enumerated() {
            let rowWidth = Double(row.count) * metrics.boxWidth + Double(max(row.count - 1, 0)) * metrics.columnGap
            let left = (pageWidth - rowWidth) / 2
            for (column, id) in row.enumerated() {
                let frame = Rect(
                    x: left + Double(column) * (metrics.boxWidth + metrics.columnGap),
                    y: rowTop[rowIndex],
                    width: metrics.boxWidth,
                    height: metrics.boxHeight
                )
                boxes.append(Box(id: id, frame: frame, row: rowIndex, layer: wrappedLayer[rowIndex]))
            }
        }

        let frames = Dictionary(uniqueKeysWithValues: boxes.map { ($0.id, $0.frame) })
        let lines: [Line] = pairs.compactMap { pair in
            guard let a = frames[pair.from], let b = frames[pair.to] else { return nil }
            let goesDown = b.y > a.y
            let start = Point(x: a.x + a.width / 2, y: goesDown ? a.y + a.height : a.y)
            let end = Point(x: b.x + b.width / 2, y: goesDown ? b.y : b.y + b.height)
            return Line(from: pair.from, to: pair.to, weight: weights[pair] ?? 0, start: start, end: end, upward: upward.contains(pair))
        }
        let height = (rowTop.last ?? 0) + (wrapped.isEmpty ? 0 : metrics.boxHeight)
        return AtlasLayout(focus: focus, boxes: boxes, lines: lines, size: Rect(x: 0, y: 0, width: pageWidth, height: height))
    }

    struct Pair: Hashable, Comparable, Sendable {
        var from: String
        var to: String
        static func < (lhs: Pair, rhs: Pair) -> Bool { (lhs.from, lhs.to) < (rhs.from, rhs.to) }
    }

    /// Edges that close a cycle in a depth-first walk in id order. Dropping
    /// them leaves a graph that has rows; they are drawn pointing up.
    static func cycleEdges(nodes: [String], pairs: [Pair]) -> Set<Pair> {
        let outgoing = Dictionary(grouping: pairs, by: \.from)
        var state: [String: Int] = [:] // 1 on the walk's path, 2 finished
        var back = Set<Pair>()
        func visit(_ node: String) {
            state[node] = 1
            for pair in outgoing[node] ?? [] {
                switch state[pair.to] {
                case 1: back.insert(pair)
                case nil: visit(pair.to)
                default: break
                }
            }
            state[node] = 2
        }
        for node in nodes where state[node] == nil { visit(node) }
        return back
    }

    /// A node sits one row below the lowest node that imports it; nodes
    /// nothing imports start at the top.
    static func rowsByLongestPath(nodes: [String], pairs: [Pair]) -> [[String]] {
        let incoming = Dictionary(grouping: pairs, by: \.to)
        var row: [String: Int] = [:]
        func rowOf(_ node: String) -> Int {
            if let known = row[node] { return known }
            let value = (incoming[node] ?? []).map { rowOf($0.from) + 1 }.max() ?? 0
            row[node] = value
            return value
        }
        var rows: [[String]] = []
        for node in nodes {
            let index = rowOf(node)
            while rows.count <= index { rows.append([]) }
            rows[index].append(node)
        }
        return rows
    }

    /// Orders each row by the mean position of its neighbours in the rows
    /// above and below, a few sweeps each way, so lines cross less.
    static func orderWithinRows(rows: [[String]], pairs: [Pair]) -> [[String]] {
        var rows = rows
        var neighbours: [String: [String]] = [:]
        for pair in pairs {
            neighbours[pair.from, default: []].append(pair.to)
            neighbours[pair.to, default: []].append(pair.from)
        }
        func sweep(_ range: [Int], reference: (Int) -> Int?) {
            for index in range {
                guard let other = reference(index), rows.indices.contains(other) else { continue }
                let position = Dictionary(uniqueKeysWithValues: rows[other].enumerated().map { ($1, Double($0)) })
                let current = Dictionary(uniqueKeysWithValues: rows[index].enumerated().map { ($1, Double($0)) })
                rows[index].sort { a, b in
                    let ka = barycenter(a, neighbours[a] ?? [], position) ?? current[a]!
                    let kb = barycenter(b, neighbours[b] ?? [], position) ?? current[b]!
                    return ka == kb ? a < b : ka < kb
                }
            }
        }
        for _ in 0..<4 {
            sweep(Array(rows.indices.dropFirst()), reference: { $0 - 1 })
            sweep(Array(rows.indices.dropLast().reversed()), reference: { $0 + 1 })
        }
        return rows
    }

    private static func barycenter(_ node: String, _ neighbours: [String], _ position: [String: Double]) -> Double? {
        let placed = neighbours.compactMap { position[$0] }
        guard !placed.isEmpty else { return nil }
        return placed.reduce(0, +) / Double(placed.count)
    }
}

extension Atlas {
    /// The folder to open first: the root, or the first folder below it that
    /// holds more than one thing, so a project wrapped in one folder skips it.
    public var startingFocus: String {
        guard var focus = nodes.first(where: { $0.parent == nil })?.id else { return "." }
        while true {
            let children = nodes.filter { $0.parent == focus }
            guard children.count == 1, let only = children.first, only.kind == .group else { return focus }
            focus = only.id
        }
    }

    /// The path from the root to `id`, for breadcrumbs.
    public func ancestry(of id: String) -> [AtlasNode] {
        let byID = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var path: [AtlasNode] = []
        var current: String? = id
        var seen = Set<String>()
        while let node = current, seen.insert(node).inserted, let found = byID[node] {
            path.insert(found, at: 0)
            current = found.parent
        }
        return path
    }

    /// `ids` and everything inside them.
    public func descendants(of ids: Set<String>) -> Set<String> {
        let children = Dictionary(grouping: nodes.filter { $0.parent != nil }, by: { $0.parent! })
        var result = ids
        var pending = Array(ids)
        while let id = pending.popLast() {
            for child in children[id] ?? [] where result.insert(child.id).inserted {
                pending.append(child.id)
            }
        }
        return result
    }

    /// The imports into or out of `ids`, for a focus attachment: the edges
    /// touching the selection, nothing more.
    public func edges(touching ids: Set<String>) -> [AtlasEdge] {
        edges.filter { ids.contains($0.from) || ids.contains($0.to) }
    }
}
