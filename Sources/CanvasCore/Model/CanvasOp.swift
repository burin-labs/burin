import Foundation
import CollaborationEngine

/// The kind of mutation an operation represents.
public enum CanvasOpKind: String, Codable, Equatable, Sendable {
    case addElement
    case deleteElement
    case setProperty
    case addComment
    case deleteComment
    case setCommentProperty
}

/// A single CRDT operation on a canvas. This is the unit of persistence, undo/redo, and sync.
public struct CanvasOp: Codable, Identifiable, Sendable {
    public let id: String
    public let canvasId: String
    public let kind: CanvasOpKind
    public let elementId: String
    public let timestamp: UInt64
    public let site: String
    public let createdAt: Date

    /// Full element snapshot (for addElement).
    public var elementSnapshot: CanvasElement?

    /// Full comment snapshot (for addComment).
    public var commentSnapshot: CanvasComment?

    /// Property name being changed (for setProperty).
    public var propertyName: String?

    /// New value (for setProperty).
    public var propertyValue: CodableValue?

    /// Previous value for undo (for setProperty).
    public var previousValue: CodableValue?

    /// Groups multiple ops into a single undo step (e.g. a drag gesture).
    public var undoGroupId: String?

    public init(
        id: String = UUID().uuidString,
        canvasId: String,
        kind: CanvasOpKind,
        elementId: String,
        timestamp: UInt64,
        site: String,
        createdAt: Date = Date(),
        elementSnapshot: CanvasElement? = nil,
        commentSnapshot: CanvasComment? = nil,
        propertyName: String? = nil,
        propertyValue: CodableValue? = nil,
        previousValue: CodableValue? = nil,
        undoGroupId: String? = nil
    ) {
        self.id = id
        self.canvasId = canvasId
        self.kind = kind
        self.elementId = elementId
        self.timestamp = timestamp
        self.site = site
        self.createdAt = createdAt
        self.elementSnapshot = elementSnapshot
        self.commentSnapshot = commentSnapshot
        self.propertyName = propertyName
        self.propertyValue = propertyValue
        self.previousValue = previousValue
        self.undoGroupId = undoGroupId
    }

    /// Reissue this semantic operation as a new CRDT write.
    public func reissued(timestamp: UInt64, site: String) -> CanvasOp {
        CanvasOp(
            canvasId: canvasId,
            kind: kind,
            elementId: elementId,
            timestamp: timestamp,
            site: site,
            elementSnapshot: elementSnapshot,
            commentSnapshot: commentSnapshot,
            propertyName: propertyName,
            propertyValue: propertyValue,
            previousValue: previousValue,
            undoGroupId: undoGroupId
        )
    }

    /// Create the inverse operation for undo.
    public func inverse() -> CanvasOp {
        switch kind {
        case .addElement:
            return CanvasOp(
                canvasId: canvasId,
                kind: .deleteElement,
                elementId: elementId,
                timestamp: timestamp,
                site: site,
                undoGroupId: undoGroupId
            )
        case .deleteElement:
            // Deletion is a tombstone (isDeleted LWW register), not a removal, so the
            // inverse must clear the tombstone rather than re-add from a snapshot the
            // caller may not carry.
            return CanvasOp(
                canvasId: canvasId,
                kind: .setProperty,
                elementId: elementId,
                timestamp: timestamp,
                site: site,
                propertyName: "isDeleted",
                propertyValue: .bool(false),
                previousValue: .bool(true),
                undoGroupId: undoGroupId
            )
        case .setProperty:
            return CanvasOp(
                canvasId: canvasId,
                kind: .setProperty,
                elementId: elementId,
                timestamp: timestamp,
                site: site,
                propertyName: propertyName,
                propertyValue: previousValue,
                previousValue: propertyValue,
                undoGroupId: undoGroupId
            )
        case .addComment:
            return CanvasOp(
                canvasId: canvasId,
                kind: .deleteComment,
                elementId: elementId,
                timestamp: timestamp,
                site: site,
                commentSnapshot: commentSnapshot,
                undoGroupId: undoGroupId
            )
        case .deleteComment:
            // Comment deletion is a tombstone (isDeleted flag), not a removal, so the
            // inverse clears the flag rather than re-adding from a possibly-absent snapshot.
            return CanvasOp(
                canvasId: canvasId,
                kind: .setCommentProperty,
                elementId: elementId,
                timestamp: timestamp,
                site: site,
                propertyName: "isDeleted",
                propertyValue: .bool(false),
                previousValue: .bool(true),
                undoGroupId: undoGroupId
            )
        case .setCommentProperty:
            return CanvasOp(
                canvasId: canvasId,
                kind: .setCommentProperty,
                elementId: elementId,
                timestamp: timestamp,
                site: site,
                propertyName: propertyName,
                propertyValue: previousValue,
                previousValue: propertyValue,
                undoGroupId: undoGroupId
            )
        }
    }
}

// MARK: - Applying operations to a document

extension CanvasDocumentData {

    /// Apply an operation to this document, mutating it in place.
    public mutating func apply(_ op: CanvasOp) {
        switch op.kind {
        case .addElement:
            if let snapshot = op.elementSnapshot {
                elements[op.elementId] = snapshot
            }

        case .deleteElement:
            if var element = elements[op.elementId] {
                mergeRegister(&element.isDeleted, value: true, timestamp: op.timestamp, site: op.site)
                elements[op.elementId] = element
            }

        case .setProperty:
            guard var element = elements[op.elementId],
                  let propName = op.propertyName,
                  let propValue = op.propertyValue else { return }

            setProperty(
                on: &element,
                name: propName,
                value: propValue,
                timestamp: op.timestamp,
                site: op.site
            )
            elements[op.elementId] = element

        case .addComment:
            if var snapshot = op.commentSnapshot {
                // Seed every field stamp with the creation op's clock so a
                // later-arriving property write that is causally older than the
                // add is rejected rather than resurrecting a stale value.
                let seed = CommentFieldStamp(timestamp: op.timestamp, site: op.site)
                for field in ["body", "state", "threadId", "isDeleted"]
                where snapshot.fieldStamps[field] == nil {
                    snapshot.fieldStamps[field] = seed
                }
                comments[op.elementId] = snapshot
            }

        case .deleteComment:
            if var comment = comments[op.elementId] {
                if applyCommentField(on: &comment, field: "isDeleted", write: op.commentWrite,
                                     mutate: { $0.isDeleted = true }) {
                    comments[op.elementId] = comment
                }
            }

        case .setCommentProperty:
            guard var comment = comments[op.elementId],
                  let propName = op.propertyName,
                  let propValue = op.propertyValue else { return }
            if setCommentProperty(on: &comment, name: propName, value: propValue,
                                  write: op.commentWrite) {
                comments[op.elementId] = comment
            }
        }

        clock.merge(remote: op.timestamp)
        updatedAt = op.createdAt
    }

    private mutating func setProperty(
        on element: inout CanvasElement,
        name: String,
        value: CodableValue,
        timestamp: UInt64,
        site: String
    ) {
        setNumericProperty(on: &element, name: name, value: value, timestamp: timestamp, site: site)
        setStringProperty(on: &element, name: name, value: value, timestamp: timestamp, site: site)
        if name == "isDeleted", let v = value.boolValue {
            mergeRegister(&element.isDeleted, value: v, timestamp: timestamp, site: site)
        }
    }

    private mutating func setNumericProperty(
        on element: inout CanvasElement,
        name: String, value: CodableValue, timestamp: UInt64, site: String
    ) {
        guard let v = value.doubleValue else { return }
        switch name {
        case "x": mergeRegister(&element.x, value: v, timestamp: timestamp, site: site)
        case "y": mergeRegister(&element.y, value: v, timestamp: timestamp, site: site)
        case "width": mergeRegister(&element.width, value: v, timestamp: timestamp, site: site)
        case "height": mergeRegister(&element.height, value: v, timestamp: timestamp, site: site)
        case "rotation": mergeRegister(&element.rotation, value: v, timestamp: timestamp, site: site)
        case "zIndex": mergeRegister(&element.zIndex, value: v, timestamp: timestamp, site: site)
        case "strokeWidth": mergeRegister(&element.strokeWidth, value: v, timestamp: timestamp, site: site)
        default: break
        }
    }

    private mutating func setStringProperty(
        on element: inout CanvasElement,
        name: String, value: CodableValue, timestamp: UInt64, site: String
    ) {
        guard let v = value.stringValue else { return }
        switch name {
        case "strokeColor": mergeRegister(&element.strokeColor, value: v, timestamp: timestamp, site: site)
        case "label": mergeRegister(&element.label, value: v, timestamp: timestamp, site: site)
        case "shapeKind": mergeRegister(&element.shapeKind, value: v, timestamp: timestamp, site: site)
        case "kind": mergeRegister(&element.kind, value: v, timestamp: timestamp, site: site)
        case "arrowSourceId": mergeRegister(&element.arrowSourceId, value: v, timestamp: timestamp, site: site)
        case "arrowTargetId": mergeRegister(&element.arrowTargetId, value: v, timestamp: timestamp, site: site)
        case "arrowSourceAnchor": mergeRegister(&element.arrowSourceAnchor, value: v, timestamp: timestamp, site: site)
        case "arrowTargetAnchor": mergeRegister(&element.arrowTargetAnchor, value: v, timestamp: timestamp, site: site)
        default: break
        }
    }

    private func mergeRegister<T: Codable & Equatable & Sendable>(
        _ register: inout LWWRegister<T>,
        value: T,
        timestamp: UInt64,
        site: String
    ) {
        register.merge(remote: LWWRegister(value, timestamp: timestamp, site: site))
    }

    /// Apply a single comment field mutation under last-writer-wins. Returns
    /// `true` if the write won (was applied) and the comment must be stored
    /// back. A write is rejected when its `(timestamp, site)` does not supersede
    /// the field's recorded stamp, mirroring `LWWRegister.merge` exactly, which
    /// makes comment convergence independent of op arrival order.
    private func applyCommentField(
        on comment: inout CanvasComment,
        field: String,
        write: CommentWrite,
        mutate: (inout CanvasComment) -> Void
    ) -> Bool {
        let current = comment.fieldStamps[field] ?? CommentFieldStamp()
        guard current.supersededBy(timestamp: write.timestamp, site: write.site) else {
            return false
        }
        mutate(&comment)
        comment.fieldStamps[field] = CommentFieldStamp(timestamp: write.timestamp, site: write.site)
        comment.updatedAt = write.updatedAt
        return true
    }

    private func setCommentProperty(
        on comment: inout CanvasComment,
        name: String,
        value: CodableValue,
        write: CommentWrite
    ) -> Bool {
        switch name {
        case "body":
            guard let body = value.stringValue else { return false }
            return applyCommentField(on: &comment, field: "body", write: write) { $0.body = body }
        case "state":
            guard let rawState = value.stringValue,
                  let state = CanvasCommentState(rawValue: rawState) else { return false }
            return applyCommentField(on: &comment, field: "state", write: write) { $0.state = state }
        case "threadId":
            let threadId = value.stringValue?.isEmpty == true ? nil : value.stringValue
            return applyCommentField(on: &comment, field: "threadId", write: write) {
                $0.threadId = threadId
            }
        case "isDeleted":
            guard let isDeleted = value.boolValue else { return false }
            return applyCommentField(on: &comment, field: "isDeleted", write: write) {
                $0.isDeleted = isDeleted
            }
        default:
            return false
        }
    }
}

// MARK: - Comment write metadata

/// The clock and display metadata carried by a comment-mutating op, bundled so
/// the LWW helpers take one context argument instead of three loose fields.
private struct CommentWrite {
    let timestamp: UInt64
    let site: String
    let updatedAt: Date
}

private extension CanvasOp {
    var commentWrite: CommentWrite {
        CommentWrite(timestamp: timestamp, site: site, updatedAt: createdAt)
    }
}
