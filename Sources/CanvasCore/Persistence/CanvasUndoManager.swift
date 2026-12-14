import Foundation

/// Manages undo/redo for canvas operations using inverse operations.
/// Each op records its inverse at creation time. Undo applies inverses as new CRDT ops,
/// which makes them safe to sync to remote peers when collaboration arrives.
public class CanvasUndoManager: @unchecked Sendable {
    private var undoStack: [[CanvasOp]] = []
    private var redoStack: [[CanvasOp]] = []
    private var currentGroup: [CanvasOp] = []
    private var isGrouping = false
    private let maxStackSize = 200

    public init() {}

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    // MARK: - Grouping

    /// Begin a logical undo group (e.g. the start of a drag gesture).
    public func beginGroup() {
        if isGrouping { endGroup() }
        isGrouping = true
        currentGroup = []
    }

    /// End the current group and push to undo stack.
    public func endGroup() {
        guard isGrouping else { return }
        isGrouping = false
        if !currentGroup.isEmpty {
            undoStack.append(currentGroup)
            if undoStack.count > maxStackSize {
                undoStack.removeFirst()
            }
            redoStack.removeAll()
        }
        currentGroup = []
    }

    /// Record an operation. If not in a group, creates a single-op group.
    public func record(_ op: CanvasOp) {
        if isGrouping {
            currentGroup.append(op)
        } else {
            undoStack.append([op])
            if undoStack.count > maxStackSize {
                undoStack.removeFirst()
            }
            redoStack.removeAll()
        }
    }

    // MARK: - Undo/Redo

    /// Undo the most recent group as fresh CRDT writes from the caller's clock.
    public func undo(nextTimestamp: () -> UInt64, site: String) -> [CanvasOp]? {
        if isGrouping { endGroup() }
        guard let group = undoStack.popLast() else { return nil }
        let inverses = group.reversed().map {
            $0.inverse().reissued(timestamp: nextTimestamp(), site: site)
        }
        redoStack.append(inverses)
        return inverses
    }

    /// Redo the most recently undone group as fresh CRDT writes.
    public func redo(nextTimestamp: () -> UInt64, site: String) -> [CanvasOp]? {
        guard let group = redoStack.popLast() else { return nil }
        let redos = group.reversed().map {
            $0.inverse().reissued(timestamp: nextTimestamp(), site: site)
        }
        undoStack.append(redos)
        return redos
    }

    /// Clear all undo/redo history.
    public func clear() {
        undoStack.removeAll()
        redoStack.removeAll()
        currentGroup.removeAll()
        isGrouping = false
    }
}
