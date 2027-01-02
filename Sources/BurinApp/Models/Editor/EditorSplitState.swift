//
//  EditorSplitState.swift
//  burin
//
//  Manages split editor pane state. Supports vertical and horizontal splits
//  with a recursive tree structure for arbitrary nesting.
//

import SwiftUI

/// Unique identifier for an editor pane
struct PaneID: Hashable, Identifiable {
    let id: UUID

    init() { self.id = UUID() }
    init(id: UUID) { self.id = id }
}

/// Direction of a split
enum SplitDirection {
    case horizontal  // side by side (left | right)
    case vertical    // stacked (top / bottom)
}

/// A node in the split tree — either a leaf (single editor) or a split container
indirect enum SplitNode: Identifiable {
    case leaf(PaneID)
    case split(id: UUID, direction: SplitDirection, first: SplitNode, second: SplitNode)

    var id: UUID {
        switch self {
        case .leaf(let pane): return pane.id
        case .split(let id, _, _, _): return id
        }
    }

    /// All leaf pane IDs in this subtree
    var allPanes: [PaneID] {
        switch self {
        case .leaf(let pane): return [pane]
        case .split(_, _, let first, let second):
            return first.allPanes + second.allPanes
        }
    }

    /// Replace the node containing the given pane with a new subtree
    func replacing(pane: PaneID, with newNode: SplitNode) -> SplitNode {
        switch self {
        case .leaf(let p):
            return p == pane ? newNode : self
        case .split(let id, let dir, let first, let second):
            return .split(
                id: id,
                direction: dir,
                first: first.replacing(pane: pane, with: newNode),
                second: second.replacing(pane: pane, with: newNode)
            )
        }
    }

    /// Remove a pane, collapsing the split if possible
    func removing(pane: PaneID) -> SplitNode? {
        switch self {
        case .leaf(let p):
            return p == pane ? nil : self
        case .split(_, _, let first, let second):
            let newFirst = first.removing(pane: pane)
            let newSecond = second.removing(pane: pane)
            if let f = newFirst, let s = newSecond {
                // Both children still exist — keep the split but with updated children
                return .split(id: UUID(), direction: self.direction!, first: f, second: s)
            }
            // One child was removed — collapse to the remaining child
            return newFirst ?? newSecond
        }
    }

    var direction: SplitDirection? {
        switch self {
        case .leaf: return nil
        case .split(_, let dir, _, _): return dir
        }
    }
}

/// Manages the overall split editor state
@MainActor
class EditorSplitState: ObservableObject {
    /// The root of the split tree
    @Published var root: SplitNode

    /// Per-pane selected file path
    @Published var paneFiles: [PaneID: String] = [:]

    /// The currently focused pane
    @Published var focusedPane: PaneID {
        didSet { if focusedPane != oldValue { didFocus?() } }
    }
    var didFocus: (() -> Void)?
    /// After a pane was added or closed. The others' editors may be made anew.
    var didRearrange: (() -> Void)?

    /// Which pane each new one was split from
    private var origins: [PaneID: PaneID] = [:]

    init() {
        let initial = PaneID()
        self.root = .leaf(initial)
        self.focusedPane = initial
    }

    /// Whether there are multiple panes
    var isSplit: Bool {
        if case .leaf = root { return false }
        return true
    }

    /// Split the focused pane in the given direction
    func split(direction: SplitDirection) {
        let newPane = PaneID()
        // Copy the current file to the new pane
        paneFiles[newPane] = paneFiles[focusedPane]
        origins[newPane] = focusedPane

        let newNode = SplitNode.split(
            id: UUID(),
            direction: direction,
            first: .leaf(focusedPane),
            second: .leaf(newPane)
        )
        root = root.replacing(pane: focusedPane, with: newNode)
        focusedPane = newPane
        didRearrange?()
    }

    /// Ignores a pane that is in use already or was closed meanwhile.
    func focus(_ pane: PaneID) {
        guard focusedPane != pane, root.allPanes.contains(pane) else { return }
        focusedPane = pane
    }

    /// Close a pane. If it's the last pane, does nothing.
    func closePane(_ pane: PaneID) {
        guard isSplit else { return }

        if let newRoot = root.removing(pane: pane) {
            root = newRoot
            paneFiles.removeValue(forKey: pane)
            origins[pane] = nil

            // If the focused pane was closed, focus the first remaining pane
            if focusedPane == pane {
                focusedPane = root.allPanes.first ?? focusedPane
            }
            didRearrange?()
        }
    }

    /// Select a file in the focused pane
    func selectFile(_ path: String) {
        paneFiles[focusedPane] = path
    }

    var fileInFocusedPane: String? { file(for: focusedPane) }

    /// In every pane that shows it. Nil empties them.
    func replace(_ path: String, with newPath: String?) {
        for (pane, file) in paneFiles where file == path { paneFiles[pane] = newPath }
    }

    func editorPane(_ pane: PaneID) -> EditorPane {
        EditorPane(id: pane, splitFrom: origins[pane])
    }

    /// Get the file for a specific pane
    func file(for pane: PaneID) -> String? {
        paneFiles[pane]
    }
}
