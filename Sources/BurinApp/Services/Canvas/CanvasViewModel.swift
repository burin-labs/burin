// CanvasViewModel.swift
// burin
//
// Observable bridge between CanvasCore (pure model) and SwiftUI canvas views.
//

import SwiftUI
import CanvasCore

@MainActor
final class CanvasViewModel: ObservableObject, Identifiable {

    let id: UUID = UUID()

    @Published private(set) var document: CanvasDocumentData
    @Published var selectedIds: Set<String> = []
    @Published var activeTool: CanvasTool = .draw
    @Published var activeColor: CanvasColor = .black

    private let store: CanvasStore
    private let undo = CanvasUndoManager()

    var canvasId: String { document.id }
    var title: String { document.name }
    var associatedPath: String? { document.associatedPath }

    var canUndo: Bool { undo.canUndo }
    var canRedo: Bool { undo.canRedo }

    init(document: CanvasDocumentData, store: CanvasStore) {
        self.document = document
        self.store = store
    }

    // MARK: - Ops

    func apply(_ op: CanvasOp, recordUndo: Bool = true) {
        document.apply(op)
        store.applyOp(op)
        if recordUndo {
            undo.record(op)
        }
        objectWillChange.send()
    }

    func performUndo() {
        guard let inverses = undo.undo(
            nextTimestamp: { document.clock.tick() },
            site: document.siteId
        ) else { return }
        for inv in inverses {
            document.apply(inv)
            store.applyOp(inv)
        }
        objectWillChange.send()
    }

    func performRedo() {
        guard let redos = undo.redo(
            nextTimestamp: { document.clock.tick() },
            site: document.siteId
        ) else { return }
        for op in redos {
            document.apply(op)
            store.applyOp(op)
        }
        objectWillChange.send()
    }

    func beginUndoGroup() { undo.beginGroup() }
    func endUndoGroup() { undo.endGroup() }

    // MARK: - Element creation

    func addShape(kind: ShapeKind, frame: CGRect) {
        let elId = document.nextElementID()
        let ts = document.clock.counter
        let el = CanvasElement.shape(
            id: elId, kind: kind, frame: frame,
            color: activeColor.rawValue,
            timestamp: ts, site: document.siteId
        )
        let op = CanvasOp(
            canvasId: canvasId, kind: .addElement,
            elementId: elId.stringKey, timestamp: ts,
            site: document.siteId, elementSnapshot: el
        )
        apply(op)
    }

    func addArrow(from startPt: CGPoint, to endPt: CGPoint) {
        let elId = document.nextElementID()
        let ts = document.clock.counter
        let el = CanvasElement.arrow(
            id: elId, from: startPt, to: endPt,
            color: activeColor.rawValue,
            timestamp: ts, site: document.siteId
        )
        let op = CanvasOp(
            canvasId: canvasId, kind: .addElement,
            elementId: elId.stringKey, timestamp: ts,
            site: document.siteId, elementSnapshot: el
        )
        apply(op)
    }

    func addText(at position: CGPoint, text: String = "") {
        let elId = document.nextElementID()
        let ts = document.clock.counter
        let el = CanvasElement.text(
            id: elId, position: position, text: text,
            color: activeColor.rawValue,
            timestamp: ts, site: document.siteId
        )
        let op = CanvasOp(
            canvasId: canvasId, kind: .addElement,
            elementId: elId.stringKey, timestamp: ts,
            site: document.siteId, elementSnapshot: el
        )
        apply(op)
    }

    @discardableResult
    func addComment(at position: CGPoint, body: String, attachedElementIds: [String] = []) -> CanvasComment? {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        _ = document.clock.tick()
        let timestamp = document.clock.counter
        let comment = CanvasComment(
            canvasId: canvasId,
            body: trimmed,
            anchor: CanvasCommentAnchor(
                x: Double(position.x),
                y: Double(position.y),
                elementIds: attachedElementIds.sorted()
            ),
            createdBySite: document.siteId
        )
        let op = CanvasOp(
            canvasId: canvasId,
            kind: .addComment,
            elementId: comment.id,
            timestamp: timestamp,
            site: document.siteId,
            commentSnapshot: comment
        )
        apply(op)
        return comment
    }

    func setCommentResolved(_ commentId: String, isResolved: Bool) {
        guard let comment = document.comments[commentId],
              comment.isResolved != isResolved else { return }
        _ = document.clock.tick()
        let op = CanvasOp(
            canvasId: canvasId,
            kind: .setCommentProperty,
            elementId: commentId,
            timestamp: document.clock.counter,
            site: document.siteId,
            propertyName: "state",
            propertyValue: .string(
                isResolved ? CanvasCommentState.resolved.rawValue : CanvasCommentState.open.rawValue
            ),
            previousValue: .string(comment.state.rawValue)
        )
        apply(op)
    }

    func setCommentThreadId(_ commentId: String, threadId: String) {
        guard let comment = document.comments[commentId],
              comment.threadId != threadId else { return }
        _ = document.clock.tick()
        let op = CanvasOp(
            canvasId: canvasId,
            kind: .setCommentProperty,
            elementId: commentId,
            timestamp: document.clock.counter,
            site: document.siteId,
            propertyName: "threadId",
            propertyValue: .string(threadId),
            previousValue: .string(comment.threadId ?? "")
        )
        apply(op, recordUndo: false)
    }

    func deleteSelected() {
        guard !selectedIds.isEmpty else { return }
        undo.beginGroup()
        for sid in selectedIds {
            _ = document.clock.tick()
            let ts = document.clock.counter
            let op = CanvasOp(
                canvasId: canvasId, kind: .deleteElement,
                elementId: sid, timestamp: ts, site: document.siteId
            )
            apply(op)
        }
        undo.endGroup()
        selectedIds.removeAll()
    }

    func moveSelected(dx: CGFloat, dy: CGFloat) {
        guard !selectedIds.isEmpty else { return }
        undo.beginGroup()
        for sid in selectedIds {
            move(elementId: sid, dx: dx, dy: dy)
        }
        undo.endGroup()
    }

    func move(elementId: String, dx: CGFloat, dy: CGFloat) {
        guard let el = document.elements[elementId] else { return }
        _ = document.clock.tick()
        let ts = document.clock.counter
        let newX = el.x.value + Double(dx)
        let newY = el.y.value + Double(dy)
        let opX = CanvasOp(
            canvasId: canvasId, kind: .setProperty,
            elementId: elementId, timestamp: ts,
            site: document.siteId,
            propertyName: "x", propertyValue: .double(newX),
            previousValue: .double(el.x.value)
        )
        _ = document.clock.tick()
        let opY = CanvasOp(
            canvasId: canvasId, kind: .setProperty,
            elementId: elementId, timestamp: document.clock.counter,
            site: document.siteId,
            propertyName: "y", propertyValue: .double(newY),
            previousValue: .double(el.y.value)
        )
        apply(opX)
        apply(opY)
    }

    func nextTimestamp() -> UInt64 {
        _ = document.clock.tick()
        return document.clock.counter
    }

    func rename(_ name: String) {
        document.name = name
        store.save(canvasId: canvasId)
        objectWillChange.send()
    }

    // MARK: - Viewport

    func updateViewport(x: CGFloat, y: CGFloat, zoom: CGFloat) {
        document.viewportX = Double(x)
        document.viewportY = Double(y)
        document.viewportZoom = Double(zoom)
        store.updateDocument(document)
    }
}

// MARK: - Tool + Color enums

enum CanvasTool: String, CaseIterable {
    case draw
    case select
    case comment
    case text
    case rectangle
    case circle
    case triangle
    case diamond
    case cylinder

    var icon: String {
        switch self {
        case .draw: return "pencil"
        case .select: return "cursorarrow"
        case .comment: return "text.bubble"
        case .text: return "textformat"
        case .rectangle: return "rectangle"
        case .circle: return "circle"
        case .triangle: return "triangle"
        case .diamond: return "diamond"
        case .cylinder: return "cylinder"
        }
    }

    var shapeKind: ShapeKind? {
        switch self {
        case .rectangle: return .rectangle
        case .circle: return .circle
        case .triangle: return .triangle
        case .diamond: return .diamond
        case .cylinder: return .cylinder
        default: return nil
        }
    }
}

enum CanvasColor: String, CaseIterable {
    case black, red, blue, green, orange, purple, teal

    var nsColor: NSColor {
        switch self {
        case .black: return NSColor(red: 0.12, green: 0.12, blue: 0.12, alpha: 1)
        case .red: return NSColor(red: 0.85, green: 0.2, blue: 0.2, alpha: 1)
        case .blue: return NSColor(red: 0.15, green: 0.35, blue: 0.85, alpha: 1)
        case .green: return NSColor(red: 0.15, green: 0.6, blue: 0.3, alpha: 1)
        case .orange: return NSColor(red: 0.9, green: 0.5, blue: 0.1, alpha: 1)
        case .purple: return NSColor(red: 0.55, green: 0.2, blue: 0.8, alpha: 1)
        case .teal: return NSColor(red: 0.1, green: 0.6, blue: 0.65, alpha: 1)
        }
    }

    var darkNSColor: NSColor {
        switch self {
        case .black: return NSColor(red: 0.9, green: 0.9, blue: 0.9, alpha: 1)
        case .red: return NSColor(red: 1.0, green: 0.45, blue: 0.45, alpha: 1)
        case .blue: return NSColor(red: 0.5, green: 0.7, blue: 1.0, alpha: 1)
        case .green: return NSColor(red: 0.4, green: 0.85, blue: 0.55, alpha: 1)
        case .orange: return NSColor(red: 1.0, green: 0.75, blue: 0.4, alpha: 1)
        case .purple: return NSColor(red: 0.8, green: 0.5, blue: 1.0, alpha: 1)
        case .teal: return NSColor(red: 0.4, green: 0.85, blue: 0.9, alpha: 1)
        }
    }

    var displayName: String { rawValue.capitalized }
}
