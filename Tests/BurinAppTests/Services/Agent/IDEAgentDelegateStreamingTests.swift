import Combine
import Dispatch
import XCTest
@testable import BurinApp

@MainActor
final class IDEAgentDelegateStreamingTests: XCTestCase {
    override func setUp() {
        super.setUp()
        StreamingPresentationDiagnostics.reset()
    }

    func testBurstPreservesEveryChunkWithOneTreePublication() {
        let tree = ConversationTree()
        let nodeID = UUID()
        tree.append(
            entry: ChatEntry(id: nodeID, kind: .assistantText, text: "", isStreaming: true),
            parentId: nil
        )
        let delegate = IDEAgentDelegate(tree: tree)
        var publicationCount = 0
        let observation = tree.objectWillChange.sink { publicationCount += 1 }

        let chunks = (0..<4_000).map { "chunk-\($0)|" }
        for chunk in chunks {
            delegate.agentDidReceiveTextDelta(chunk, nodeId: nodeID)
        }
        XCTAssertEqual(publicationCount, 0, "transport fragments must not publish immediately")

        delegate.flushPendingStreamingUpdatesForTests()

        XCTAssertEqual(tree.nodes[nodeID]?.entry.text, chunks.joined())
        XCTAssertEqual(publicationCount, 1, "one buffered node must produce one tree publication")
        XCTAssertEqual(
            StreamingPresentationDiagnostics.snapshot(),
            StreamingPresentationMetrics(
                receivedChunkCount: 4_000,
                flushCount: 1,
                maxBufferedChunkCount: 4_000
            )
        )
        withExtendedLifetime(observation) {}
    }

    func testAutomationBurstUsesFirstRealTextNodeAndFiresOnlyOnce() async {
        let tree = ConversationTree()
        let delegate = IDEAgentDelegate(tree: tree, automationStreamingBurstCount: 4)

        let firstNodeID = delegate.agentDidCreateTextNode()
        delegate.agentDidReceiveTextDelta("fixture-owned-reply", nodeId: firstNodeID)
        await waitForQueuedNodeCreation()
        delegate.flushPendingStreamingUpdatesForTests()

        let secondNodeID = delegate.agentDidCreateTextNode()
        delegate.agentDidReceiveTextDelta("later", nodeId: secondNodeID)
        await waitForQueuedNodeCreation()
        delegate.flushPendingStreamingUpdatesForTests()

        XCTAssertEqual(tree.nodes[firstNodeID]?.entry.text, "xxxxfixture-owned-reply")
        XCTAssertEqual(tree.nodes[secondNodeID]?.entry.text, "later")
        XCTAssertEqual(
            StreamingPresentationDiagnostics.snapshot(),
            StreamingPresentationMetrics(
                receivedChunkCount: 6,
                flushCount: 2,
                maxBufferedChunkCount: 5
            )
        )
    }

    func testFlushPreservesFirstSeenNodeOrderAndThinkingText() {
        let tree = ConversationTree()
        let thinkingID = UUID()
        let textID = UUID()
        tree.append(entry: ChatEntry(id: thinkingID, kind: .thinkingStep, text: ""), parentId: nil)
        tree.append(entry: ChatEntry(id: textID, kind: .assistantText, text: ""), parentId: nil)
        let delegate = IDEAgentDelegate(tree: tree)

        delegate.agentDidReceiveThinkingDelta("think-1", nodeId: thinkingID)
        delegate.agentDidReceiveTextDelta("answer-1", nodeId: textID)
        delegate.agentDidReceiveThinkingDelta("think-2", nodeId: thinkingID)
        delegate.agentDidReceiveTextDelta("answer-2", nodeId: textID)
        delegate.flushPendingStreamingUpdatesForTests()

        XCTAssertEqual(tree.nodes[thinkingID]?.entry.text, "think-1think-2")
        XCTAssertEqual(tree.nodes[textID]?.entry.text, "answer-1answer-2")
        XCTAssertEqual(StreamingPresentationDiagnostics.snapshot().flushCount, 1)
    }

    func testImmediateDeltaAfterNodeCreationIsNotDropped() async {
        let tree = ConversationTree()
        let delegate = IDEAgentDelegate(tree: tree)

        let nodeID = delegate.agentDidCreateTextNode()
        delegate.agentDidReceiveTextDelta("first", nodeId: nodeID)
        await waitForQueuedNodeCreation()

        XCTAssertEqual(tree.nodes[nodeID]?.entry.text, "first")
    }

    func testQueuedReplyNodesRetainTheirTextUntilEachNodeExists() async {
        let tree = ConversationTree()
        let delegate = IDEAgentDelegate(tree: tree)

        let first = delegate.agentDidCreateTextNode()
        delegate.agentDidReceiveTextDelta("Before the tool.", nodeId: first)
        delegate.agentDidFinishTextNode(first)
        let final = delegate.agentDidCreateTextNode()
        delegate.agentDidReceiveTextDelta("Final ", nodeId: final)
        delegate.agentDidReceiveTextDelta("answer.", nodeId: final)
        delegate.agentDidComplete(summary: nil)
        await waitForQueuedNodeCreation()

        XCTAssertEqual(tree.nodes[first]?.entry.text, "Before the tool.")
        XCTAssertEqual(tree.nodes[final]?.entry.text, "Final answer.")
        XCTAssertEqual(tree.nodes[first]?.entry.isStreaming, false)
        XCTAssertEqual(tree.nodes[final]?.entry.isStreaming, false)
    }

    /// A FIFO main-queue fence proves the delegate's queued node append ran
    /// before assertions. `Task.yield()` does not guarantee that ordering.
    /// A finished message must stop drawing the streaming caret. Before the
    /// finish hook, nothing cleared the flag, so every completed reply ended
    /// in a block glyph.
    func testFinishedTextNodeStopsStreaming() async {
        let tree = ConversationTree()
        let delegate = IDEAgentDelegate(tree: tree)

        // Harn flushes a text node before it opens the next one.
        let earlierID = delegate.agentDidCreateTextNode()
        delegate.agentDidReceiveTextDelta("before the tool call", nodeId: earlierID)
        await waitForQueuedNodeCreation()
        XCTAssertEqual(tree.nodes[earlierID]?.entry.isStreaming, true)

        delegate.agentDidFinishTextNode(earlierID)
        await waitForQueuedNodeCreation()
        XCTAssertEqual(tree.nodes[earlierID]?.entry.isStreaming, false)
        XCTAssertEqual(tree.nodes[earlierID]?.entry.text, "before the tool call")

        let finalID = delegate.agentDidCreateTextNode()
        delegate.agentDidReceiveTextDelta("final answer", nodeId: finalID)
        await waitForQueuedNodeCreation()
        XCTAssertEqual(tree.nodes[finalID]?.entry.isStreaming, true)

        delegate.agentDidComplete(summary: nil)
        await waitForQueuedNodeCreation()
        XCTAssertEqual(tree.nodes[finalID]?.entry.isStreaming, false)
        XCTAssertEqual(tree.nodes[finalID]?.entry.text, "final answer")
    }

    private func waitForQueuedNodeCreation() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
