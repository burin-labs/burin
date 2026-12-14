import Foundation

/// Authored context for one bounded paper region. Execution starts only from
/// an explicit submit; interpreting this context is read-only.
public struct WorkIntent: Codable, Sendable, Equatable {
    public static let mediaType = "application/vnd.burin.work-intent+json"
    public enum Mode: String, Codable, Sendable {
        case explore, execute, correct, retarget
        public var changesActiveTurn: Bool { self == .correct || self == .retarget }
    }
    public struct Anchor: Codable, Sendable, Equatable {
        public var kind: String
        public var id: String
        public var revision: String?
        public init(kind: String, id: String, revision: String? = nil) {
            self.kind = kind; self.id = id; self.revision = revision
        }
    }
    public var regionID: UUID
    public var revision: UInt64
    public var mode: Mode
    public var anchors: [Anchor]
    public init(regionID: UUID, revision: UInt64, mode: Mode, anchors: [Anchor] = []) {
        self.regionID = regionID; self.revision = revision; self.mode = mode; self.anchors = anchors
    }
}

/// Model-produced semantics, rendered with the existing diagram primitives.
/// These labels and relationships grant no control or verification authority.
public struct NotebookDrawing: Codable, Sendable, Equatable {
    public var summary: String
    public var diagram: RecognizedDiagram

    public init(summary: String, diagram: RecognizedDiagram) {
        self.summary = summary; self.diagram = diagram
    }

    public func validate() throws {
        let ids = Set(diagram.shapes.map(\.id))
        let connectors = Set(diagram.connectors.map(\.id))
        func bounded(_ rect: Rect) -> Bool {
            [rect.x, rect.y, rect.width, rect.height].allSatisfy(\.isFinite)
                && rect.x >= 0 && rect.y >= 0 && rect.width > 0 && rect.height > 0
                && rect.x + rect.width <= 800 && rect.y + rect.height <= 520
        }
        guard summary.count <= 1200, diagram.shapes.count <= 12,
              ids.count == diagram.shapes.count,
              connectors.count == diagram.connectors.count,
              diagram.connectors.count <= 24, diagram.labels.count <= 24,
              diagram.shapes.allSatisfy({ bounded($0.bounds) }),
              diagram.labels.allSatisfy({ bounded($0.bounds) && $0.text.count <= 180 && ($0.shapeID == nil || ids.contains($0.shapeID!)) && ($0.connectorID == nil || connectors.contains($0.connectorID!)) }),
              diagram.connectors.allSatisfy({ connector in
                  (connector.fromShapeID == nil || ids.contains(connector.fromShapeID!))
                    && (connector.toShapeID == nil || ids.contains(connector.toShapeID!))
                    && (2...32).contains(connector.points.count)
                    && connector.points.allSatisfy { $0.x.isFinite && $0.y.isFinite && (0...800).contains($0.x) && (0...520).contains($0.y) }
              }) else { throw CocoaError(.coderReadCorrupt) }
    }
}

public struct NotebookEvidence: Codable, Sendable, Equatable {
    public var state: String
    public var verifiedPaths: [String]
    public var pending: Int
    public var unassigned: Int
    public var observedTools: Int
    public var failedTools: [String]
    public var truncated: Bool
    public init(state: String, verifiedPaths: [String], pending: Int, unassigned: Int, observedTools: Int, failedTools: [String], truncated: Bool) {
        self.state = state; self.verifiedPaths = verifiedPaths; self.pending = pending; self.truncated = truncated
        self.unassigned = unassigned; self.observedTools = observedTools; self.failedTools = failedTools
    }
}

public struct CompanionIllustration: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var target: CompanionTarget
    public var regionID: UUID
    public var revision: UInt64
    public var sourceHash: String
    public var sourceEventIDs: [Int]
    public var drawing: NotebookDrawing
    public var model: String
    public var costUSD: Double?
    public var evidence: NotebookEvidence?

    public init(id: String, target: CompanionTarget, regionID: UUID, revision: UInt64, sourceHash: String, sourceEventIDs: [Int], drawing: NotebookDrawing, model: String, costUSD: Double?) {
        self.id = id; self.target = target; self.regionID = regionID; self.revision = revision
        self.sourceHash = sourceHash; self.sourceEventIDs = sourceEventIDs; self.drawing = drawing
        self.model = model; self.costUSD = costUSD
    }
}
