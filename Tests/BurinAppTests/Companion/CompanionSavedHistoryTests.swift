import BurinCompanionKit
import BurinCore
import Foundation
import XCTest
@testable import BurinApp

@MainActor
final class CompanionSavedHistoryTests: XCTestCase {
    func testCanonicalSavedHistoryKeepsConversationAndToolsWithoutInternalDiagnostics() async throws {
        let nodes = try [
            node("user", category: "message", role: "user", text: "Build my drawing"),
            node("checkpoint", category: "event", role: "assistant", text: "loop_checkpoint"),
            node("context", category: "event", role: "system", text: "<context-directives>Internal context</context-directives>"),
            node("tool", category: "tool", role: "tool", text: "run"),
            node("assistant", category: "message", role: "assistant", text: "Implemented your sketch")
        ]
        let history = ChatHistoryService(projectRoot: nil)
        let saved = history.savedMessages(from: nodes)
        let restored = history.restoreEntries(from: saved)
        XCTAssertEqual(restored.count, 5, "canonical diagnostics remain available to the Mac's debug view")
        let entries = restored.compactMap(CompanionTranscriptProjector.entry)
        XCTAssertEqual(entries.map(\.kind), [.user, .tool, .assistant])
        XCTAssertEqual(entries.first?.text, "Build my drawing")
        XCTAssertEqual(entries.last?.text, "Implemented your sketch")
        let target = CompanionTarget(projectID: "/project", conversation: .session("task"))
        let page = try CompanionTranscriptProjector.savedPage(.init(target: target), entries: entries, sourceTruncated: false)
        XCTAssertEqual(page.entries.map(\.id), entries.map(\.id))
        XCTAssertFalse(page.hasMore)

        let conversation = ConversationManager()
        conversation.entries = restored
        conversation.restoreCanonicalTranscript(restored, sessionID: "task")
        XCTAssertEqual(CompanionTranscriptProjector.entries(for: conversation).map(\.kind), [.tool, .user, .assistant],
                       "reconnect must respect the same classification as saved history")
        let delegate = IDEAgentDelegate(tree: conversation.tree, manager: conversation)
        let thinkingID = delegate.agentDidCreateThinkingNode(initialText: "Checking the drawing")
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(conversation.tree.nodes[thinkingID]?.entry.stream, .internalDebug)
        conversation.transcriptStore.apply(.beginThinking(id: thinkingID, initial: "Checking the drawing", createdAt: .now))
        conversation.transcriptStore.apply(.finishThinking(id: thinkingID))
        XCTAssertTrue(CompanionTranscriptProjector.entries(for: conversation).contains { $0.kind == .thinking && $0.text == "Checking the drawing" },
                      "live thinking created by the real delegate remains visible")
        withExtendedLifetime(delegate) {}
    }

    private func node(_ id: String, category: String, role: String, text: String) throws -> LocalAgentSessionTimelineNode {
        let data = try JSONSerialization.data(withJSONObject: [
            "id": id, "children": [], "category": category, "kind": category,
            "name": text, "status": "completed", "order": 0,
            "attributes": ["role": role], "references": [], "links": []
        ])
        return try JSONDecoder().decode(LocalAgentSessionTimelineNode.self, from: data)
    }
}
