//
//  ConversationTree.swift
//  burin
//
//  Tree-based conversation model that supports branching conversations.
//  Retry creates sibling responses; users can navigate between alternatives.
//  The UI still renders a linear list (the active path) with branch indicators.
//

import Combine
import Foundation

// MARK: - Streaming Message

/// The text of one reply while it arrives. Only that reply's row observes it,
/// so new text redraws the row and nothing else.
@MainActor
final class StreamingMessage: ObservableObject {
    @Published fileprivate(set) var text: String

    fileprivate init(text: String) {
        self.text = text
    }
}

// MARK: - Node Status

enum NodeStatus {
    case complete
    case streaming
    case cancelled
}

// MARK: - Chat Node

struct ChatNode: Identifiable {
    let id: UUID
    var parentId: UUID?
    var children: [UUID]
    var activeChildIndex: Int
    var entry: ChatEntry
    var status: NodeStatus

    init(id: UUID = UUID(), parentId: UUID? = nil, entry: ChatEntry, status: NodeStatus = .complete) {
        self.id = id
        self.parentId = parentId
        self.children = []
        self.activeChildIndex = 0
        self.entry = entry
        self.status = status
    }
}

// MARK: - Conversation Tree

@MainActor
class ConversationTree: ObservableObject {
    /// Every change publishes `objectWillChange`, including streamed text.
    @Published var nodes: [UUID: ChatNode] = [:] {
        willSet { if !isAppendingStreamedText { structureWillChange.send() } }
        didSet { cachedActivePath = nil }
    }
    @Published private(set) var rootId: UUID?

    /// Fires before every change except more text for a reply already on
    /// screen. Views that draw the whole conversation follow this publisher;
    /// the reply's own row follows its `StreamingMessage`.
    let structureWillChange = PassthroughSubject<Void, Never>()
    private var isAppendingStreamedText = false
    private var streamingMessages: [UUID: StreamingMessage] = [:]

    /// Cached active path — invalidated on any tree mutation
    private var cachedActivePath: [ChatNode]?

    /// Returns the linear path from root through active children (cached)
    func activePath() -> [ChatNode] {
        if let cached = cachedActivePath { return cached }
        guard let rootId = rootId, let root = nodes[rootId] else { return [] }
        var path: [ChatNode] = [root]
        var current = root
        while !current.children.isEmpty {
            let idx = min(current.activeChildIndex, current.children.count - 1)
            let childId = current.children[idx]
            guard let child = nodes[childId] else { break }
            path.append(child)
            current = child
        }
        cachedActivePath = path
        return path
    }

    /// Invalidate the derived path cache. Mutations assign `@Published` storage,
    /// which already emits `objectWillChange`; sending it again doubles every
    /// SwiftUI invalidation on the streaming hot path.
    private func invalidate() {
        cachedActivePath = nil
    }

    /// Append a node as a child of the given parent (or as root if no parent)
    @discardableResult
    func append(entry: ChatEntry, parentId: UUID?) -> UUID {
        let nodeId = entry.id
        var node = ChatNode(id: nodeId, parentId: parentId, entry: entry)
        if entry.isStreaming {
            streamingMessages[nodeId] = StreamingMessage(text: entry.text)
        }

        if let parentId = parentId {
            node.parentId = parentId
            nodes[nodeId] = node
            if var parent = nodes[parentId] {
                parent.children.append(nodeId)
                parent.activeChildIndex = parent.children.count - 1
                nodes[parentId] = parent
            }
        } else {
            // First node becomes root, or append as child of current leaf
            if rootId == nil {
                nodes[nodeId] = node
                rootId = nodeId
            } else {
                // Find the active leaf and append there
                let leaf = activeLeaf()
                node.parentId = leaf?.id
                nodes[nodeId] = node
                if let leafId = leaf?.id, var leafNode = nodes[leafId] {
                    leafNode.children.append(nodeId)
                    leafNode.activeChildIndex = leafNode.children.count - 1
                    nodes[leafId] = leafNode
                }
            }
        }

        invalidate()
        return nodeId
    }

    /// Add an alternative sibling response (for retry). Returns the new node's ID.
    @discardableResult
    func addSibling(entry: ChatEntry, siblingOf siblingId: UUID) -> UUID {
        guard let sibling = nodes[siblingId], let parentId = sibling.parentId else {
            // No parent — replace at root level
            return append(entry: entry, parentId: nil)
        }

        let nodeId = entry.id
        let node = ChatNode(id: nodeId, parentId: parentId, entry: entry)
        nodes[nodeId] = node

        if var parent = nodes[parentId] {
            parent.children.append(nodeId)
            parent.activeChildIndex = parent.children.count - 1
            nodes[parentId] = parent
        }

        invalidate()
        return nodeId
    }

    /// Switch the active child at a branch point
    func switchBranch(nodeId: UUID, childIndex: Int) {
        guard var node = nodes[nodeId] else { return }
        guard childIndex >= 0 && childIndex < node.children.count else { return }
        node.activeChildIndex = childIndex
        nodes[nodeId] = node
        invalidate()
    }

    /// Rollback: make this node the last in the active path by removing its children from the active path
    /// (children are preserved in the tree for potential future navigation)
    func rollbackTo(nodeId: UUID) {
        guard var node = nodes[nodeId] else { return }
        // Clear children so this becomes the leaf of the active path
        // We keep the child nodes in the dictionary but detach them
        node.children = []
        node.activeChildIndex = 0
        nodes[nodeId] = node
        invalidate()
    }

    /// Branch count for a node: which sibling is active and how many total siblings exist
    func branchCount(for nodeId: UUID) -> (current: Int, total: Int) {
        guard let node = nodes[nodeId], let parentId = node.parentId,
              let parent = nodes[parentId] else {
            return (current: 1, total: 1)
        }
        guard let idx = parent.children.firstIndex(of: nodeId) else {
            return (current: 1, total: parent.children.count)
        }
        return (current: idx + 1, total: parent.children.count)
    }

    /// Build the API message history from the active path
    func buildMessageHistory() -> [[String: Any]] {
        var history: [[String: Any]] = []
        for node in activePath() {
            switch node.entry.kind {
            case .userMessage:
                history.append(["role": "user", "content": node.entry.text])
            case .assistantText, .plannerQuestion, .plannerPlan:
                if !node.entry.text.isEmpty {
                    history.append(["role": "assistant", "content": node.entry.text])
                }
            case .toolCall, .thinkingStep, .subAgentActivity, .explorationResult, .pipelinePhase,
                 .artifact:
                break
            }
        }
        return history
    }

    /// Find the active leaf node
    private func activeLeaf() -> ChatNode? {
        let path = activePath()
        return path.last
    }

    /// Find the first node in the active path that starts an assistant turn
    /// (the first assistant entry after the last user message)
    func firstAssistantNodeInLastTurn() -> ChatNode? {
        let path = activePath()
        // Walk backwards to find the last user message, then return the node after it
        guard let lastUserIdx = path.lastIndex(where: { $0.entry.kind == .userMessage }) else { return nil }
        let assistantIdx = lastUserIdx + 1
        guard assistantIdx < path.count else { return nil }
        return path[assistantIdx]
    }

    /// Remove all nodes from the active path after a given node (for retry/rollback)
    func removeActiveDescendants(of nodeId: UUID) {
        guard var node = nodes[nodeId] else { return }
        // Recursively remove active descendants
        func removeDescendants(from id: UUID) {
            guard let n = nodes[id] else { return }
            for childId in n.children {
                removeDescendants(from: childId)
                nodes.removeValue(forKey: childId)
                streamingMessages.removeValue(forKey: childId)
            }
        }
        // Only remove the currently active branch's descendants
        if !node.children.isEmpty {
            let activeIdx = min(node.activeChildIndex, node.children.count - 1)
            let activeChildId = node.children[activeIdx]
            removeDescendants(from: activeChildId)
            nodes.removeValue(forKey: activeChildId)
            streamingMessages.removeValue(forKey: activeChildId)
            node.children.remove(at: activeIdx)
            node.activeChildIndex = max(0, node.children.count - 1)
            nodes[nodeId] = node
        }
        invalidate()
    }

    /// Clear the entire tree
    func clear() {
        nodes.removeAll()
        streamingMessages.removeAll()
        rootId = nil
        invalidate()
    }

    /// The live text of a reply that arrived in this session. It outlives the
    /// stream so the row keeps its identity when the reply finishes.
    func streamingMessage(for id: UUID) -> StreamingMessage? {
        streamingMessages[id]
    }

    /// Adds streamed text to a message. The first text makes the row appear, so
    /// it counts as a structural change; later text reaches only the row.
    func appendText(_ delta: String, to id: UUID) {
        guard let node = nodes[id] else { return }
        guard let message = streamingMessages[id], node.entry.isStreaming, !node.entry.text.isEmpty else {
            updateEntry(id: id) { $0.text += delta }
            return
        }
        let path = cachedActivePath
        isAppendingStreamedText = true
        nodes[id]?.entry.text += delta
        isAppendingStreamedText = false
        if var path, let updated = nodes[id], let index = path.lastIndex(where: { $0.id == id }) {
            path[index] = updated
            cachedActivePath = path
        }
        message.text += delta
    }

    /// Update an entry in-place by its ID
    func updateEntry(id: UUID, _ transform: (inout ChatEntry) -> Void) {
        guard var node = nodes[id] else { return }
        transform(&node.entry)
        nodes[id] = node
        if let message = streamingMessages[id], message.text != node.entry.text {
            message.text = node.entry.text
        }
        invalidate()
    }

    /// Close every entry still marked as streaming. A terminal turn owns no
    /// live text, so a flag left set would keep drawing the streaming caret
    /// under a finished message.
    func finishStreamingEntries() {
        let streamingIDs = nodes.values.filter(\.entry.isStreaming).map(\.id)
        guard !streamingIDs.isEmpty else { return }
        for id in streamingIDs {
            nodes[id]?.entry.isStreaming = false
        }
        invalidate()
    }

    /// Find the last node in the active path matching a predicate
    func lastActiveNode(where predicate: (ChatNode) -> Bool) -> ChatNode? {
        return activePath().last(where: predicate)
    }

    /// Find the first node in the active path matching a predicate
    func firstActiveNode(where predicate: (ChatNode) -> Bool) -> ChatNode? {
        return activePath().first(where: predicate)
    }

    /// Find the index of a node in the active path
    func activePathIndex(of nodeId: UUID) -> Int? {
        return activePath().firstIndex(where: { $0.id == nodeId })
    }
}
