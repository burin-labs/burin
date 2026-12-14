import Foundation
import CollaborationEngine

// MARK: - Shape kinds

public enum ShapeKind: String, Codable, CaseIterable, Sendable {
    case rectangle
    case square
    case circle
    case ellipse
    case triangle
    case diamond
    case cylinder
    case stickyNote
}

/// The broad category of a canvas element.
public enum ElementKind: String, Codable, Sendable {
    case shape
    case arrow
    case text
    case stickyNote
}

/// Position on an arrow where a label is attached.
public enum ArrowLabelPosition: String, Codable, Sendable {
    case start
    case middle
    case end
}

/// Edge of a shape where an arrow connects.
public enum AnchorEdge: String, Codable, Sendable {
    case top, bottom, left, right, auto
}

// MARK: - Supporting types

/// A label attached to an arrow at a specific position.
public struct ArrowLabel: Codable, Equatable, Sendable {
    public var text: String
    public var position: ArrowLabelPosition

    public init(text: String, position: ArrowLabelPosition) {
        self.text = text
        self.position = position
    }
}

/// An @mention reference embedded in a label.
public struct CanvasMention: Codable, Hashable, Sendable {
    public let range: CodableRange
    public let targetPath: String
    public let targetCanvasId: String?
    public let displayName: String

    public init(
        range: CodableRange,
        targetPath: String,
        targetCanvasId: String? = nil,
        displayName: String
    ) {
        self.range = range
        self.targetPath = targetPath
        self.targetCanvasId = targetCanvasId
        self.displayName = displayName
    }
}

/// Codable integer range (since Range<Int> isn't Codable).
public struct CodableRange: Codable, Hashable, Sendable {
    public let lowerBound: Int
    public let upperBound: Int

    public init(_ range: Range<Int>) {
        self.lowerBound = range.lowerBound
        self.upperBound = range.upperBound
    }

    public var range: Range<Int> { lowerBound..<upperBound }
}

// MARK: - Canvas element

/// A single element on the canvas. Every mutable property is an LWW register.
public struct CanvasElement: Codable, Identifiable, Sendable {
    public let id: ElementID

    // Element type
    public var kind: LWWRegister<String>
    public var shapeKind: LWWRegister<String>

    // Geometry
    public var x: LWWRegister<Double>
    public var y: LWWRegister<Double>
    public var width: LWWRegister<Double>
    public var height: LWWRegister<Double>
    public var rotation: LWWRegister<Double>

    // Visual
    public var zIndex: LWWRegister<Double>
    public var strokeColor: LWWRegister<String>
    public var strokeWidth: LWWRegister<Double>

    // Text
    public var label: LWWRegister<String>
    public var mentions: LWWRegister<[CanvasMention]>

    // Arrow connections
    public var arrowSourceId: LWWRegister<String>
    public var arrowTargetId: LWWRegister<String>
    public var arrowSourceAnchor: LWWRegister<String>
    public var arrowTargetAnchor: LWWRegister<String>
    public var arrowLabels: LWWRegister<[ArrowLabel]>

    // Tombstone
    public var isDeleted: LWWRegister<Bool>

    // MARK: - Convenience

    public var frame: CanvasRect {
        CanvasRect(x: x.value, y: y.value, width: width.value, height: height.value)
    }

    public var elementKind: ElementKind? {
        ElementKind(rawValue: kind.value)
    }

    public var shape: ShapeKind? {
        ShapeKind(rawValue: shapeKind.value)
    }

    // MARK: - Factory

    public static func shape(
        id: ElementID,
        kind: ShapeKind,
        frame: CanvasRect,
        color: String = "black",
        timestamp: UInt64,
        site: String
    ) -> CanvasElement {
        CanvasElement(
            id: id,
            kind: .init("shape", timestamp: timestamp, site: site),
            shapeKind: .init(kind.rawValue, timestamp: timestamp, site: site),
            x: .init(frame.origin.x, timestamp: timestamp, site: site),
            y: .init(frame.origin.y, timestamp: timestamp, site: site),
            width: .init(frame.size.width, timestamp: timestamp, site: site),
            height: .init(frame.size.height, timestamp: timestamp, site: site),
            rotation: .init(0, timestamp: timestamp, site: site),
            zIndex: .init(0, timestamp: timestamp, site: site),
            strokeColor: .init(color, timestamp: timestamp, site: site),
            strokeWidth: .init(2, timestamp: timestamp, site: site),
            label: .init("", timestamp: timestamp, site: site),
            mentions: .init([], timestamp: timestamp, site: site),
            arrowSourceId: .init("", timestamp: timestamp, site: site),
            arrowTargetId: .init("", timestamp: timestamp, site: site),
            arrowSourceAnchor: .init("auto", timestamp: timestamp, site: site),
            arrowTargetAnchor: .init("auto", timestamp: timestamp, site: site),
            arrowLabels: .init([], timestamp: timestamp, site: site),
            isDeleted: .init(false, timestamp: timestamp, site: site)
        )
    }

    public static func arrow(
        id: ElementID,
        from start: CanvasPoint,
        to end: CanvasPoint,
        color: String = "black",
        timestamp: UInt64,
        site: String
    ) -> CanvasElement {
        CanvasElement(
            id: id,
            kind: .init("arrow", timestamp: timestamp, site: site),
            shapeKind: .init("", timestamp: timestamp, site: site),
            x: .init(start.x, timestamp: timestamp, site: site),
            y: .init(start.y, timestamp: timestamp, site: site),
            width: .init(end.x, timestamp: timestamp, site: site),
            height: .init(end.y, timestamp: timestamp, site: site),
            rotation: .init(0, timestamp: timestamp, site: site),
            zIndex: .init(0, timestamp: timestamp, site: site),
            strokeColor: .init(color, timestamp: timestamp, site: site),
            strokeWidth: .init(2, timestamp: timestamp, site: site),
            label: .init("", timestamp: timestamp, site: site),
            mentions: .init([], timestamp: timestamp, site: site),
            arrowSourceId: .init("", timestamp: timestamp, site: site),
            arrowTargetId: .init("", timestamp: timestamp, site: site),
            arrowSourceAnchor: .init("auto", timestamp: timestamp, site: site),
            arrowTargetAnchor: .init("auto", timestamp: timestamp, site: site),
            arrowLabels: .init([], timestamp: timestamp, site: site),
            isDeleted: .init(false, timestamp: timestamp, site: site)
        )
    }

    public static func text(
        id: ElementID,
        position: CanvasPoint,
        text: String,
        color: String = "black",
        timestamp: UInt64,
        site: String
    ) -> CanvasElement {
        CanvasElement(
            id: id,
            kind: .init("text", timestamp: timestamp, site: site),
            shapeKind: .init("", timestamp: timestamp, site: site),
            x: .init(position.x, timestamp: timestamp, site: site),
            y: .init(position.y, timestamp: timestamp, site: site),
            width: .init(200, timestamp: timestamp, site: site),
            height: .init(24, timestamp: timestamp, site: site),
            rotation: .init(0, timestamp: timestamp, site: site),
            zIndex: .init(0, timestamp: timestamp, site: site),
            strokeColor: .init(color, timestamp: timestamp, site: site),
            strokeWidth: .init(1, timestamp: timestamp, site: site),
            label: .init(text, timestamp: timestamp, site: site),
            mentions: .init([], timestamp: timestamp, site: site),
            arrowSourceId: .init("", timestamp: timestamp, site: site),
            arrowTargetId: .init("", timestamp: timestamp, site: site),
            arrowSourceAnchor: .init("auto", timestamp: timestamp, site: site),
            arrowTargetAnchor: .init("auto", timestamp: timestamp, site: site),
            arrowLabels: .init([], timestamp: timestamp, site: site),
            isDeleted: .init(false, timestamp: timestamp, site: site)
        )
    }
}
