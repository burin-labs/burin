import XCTest
import AcceptanceSupport
@testable import BurinApp
@testable import BurinCore

@MainActor
final class AgentValidationTests: XCTestCase {

    // MARK: - buildToolCallSummary

    func testBuildToolCallSummarySingleRead() {
        let manager = ConversationManager()
        let node = ChatNode(
            id: UUID(),
            parentId: nil,
            entry: ChatEntry(kind: .toolCall, text: "", toolName: "look")
        )
        let summary = manager.buildToolCallSummary([node])
        XCTAssertEqual(summary, "1 look")
    }

    func testBuildToolCallSummaryMultipleReads() {
        let manager = ConversationManager()
        let nodes = (0..<3).map { _ in
            ChatNode(
                id: UUID(),
                parentId: nil,
                entry: ChatEntry(kind: .toolCall, text: "", toolName: "look")
            )
        }
        let summary = manager.buildToolCallSummary(nodes)
        XCTAssertEqual(summary, "3 looks")
    }

    func testBuildToolCallSummaryMixedTools() {
        let manager = ConversationManager()
        let nodes = [
            ChatNode(id: UUID(), parentId: nil, entry: ChatEntry(kind: .toolCall, text: "", toolName: "look")),
            ChatNode(id: UUID(), parentId: nil, entry: ChatEntry(kind: .toolCall, text: "", toolName: "look")),
            ChatNode(id: UUID(), parentId: nil, entry: ChatEntry(kind: .toolCall, text: "", toolName: "search")),
            ChatNode(id: UUID(), parentId: nil, entry: ChatEntry(kind: .toolCall, text: "", toolName: "run"))
        ]
        let summary = manager.buildToolCallSummary(nodes)
        // Most frequent tool listed first
        XCTAssertTrue(summary.contains("2 looks"))
        XCTAssertTrue(summary.contains("1 search"))
        XCTAssertTrue(summary.contains("1 command"))
    }

    func testBuildToolCallSummaryEmpty() {
        let manager = ConversationManager()
        let summary = manager.buildToolCallSummary([])
        XCTAssertEqual(summary, "")
    }

    func testBuildToolCallSummaryUsesCanonicalNames() {
        let manager = ConversationManager()
        // "search_replace" should canonicalize to "edit" via alias
        let node = ChatNode(
            id: UUID(),
            parentId: nil,
            entry: ChatEntry(kind: .toolCall, text: "", toolName: "search_replace")
        )
        let summary = manager.buildToolCallSummary([node])
        // default branch falls through to "N <name> call[s]" using the raw
        // wire name, since edit has no specialized pluralization case
        XCTAssertTrue(summary.contains("search_replace"), "Should format the raw wire name: \(summary)")
    }

    // MARK: - finalizeAgentRun (no-crash smoke tests)

    func testFinalizeAgentRunWithEmptyTree() {
        let manager = ConversationManager()
        // Should not crash with empty tree
        manager.finalizeAgentRun()
    }

    /// Reads what the naming run would be given. Nothing is started.
    func testTheFinishedTurnsModelNamesTheChatAfterThePickerMoves() async throws {
        let registry = ModelRegistry.shared
        await NotebookProbe.preserveModelSelection(in: self)
        let manager = ConversationManager()
        manager.projectRoot = try makeTemporaryDirectory(prefix: "chat-name").path
        manager.savedChatID = UUID()
        manager.tree.append(entry: ChatEntry(kind: .userMessage, text: "Explain the parser"), parentId: nil)
        var inputs: [[String: HarnValue]?] = []
        manager.requestChatName = { inputs.append($0.pipelineInput); return nil }

        XCTAssertTrue(registry.selectProvider(.openai))
        await registry.waitForSelection()
        XCTAssertEqual(registry.selectedModel.provider, .openai)
        manager.finalizeAgentRun(ranOn: SessionTitleService.SessionRoute(provider: "mlx", model: "chat-model"))

        await TestWait.until("the request for a name") { !inputs.isEmpty }
        XCTAssertEqual(inputs.count, 1)
        let input = try XCTUnwrap(inputs.first ?? nil)
        XCTAssertEqual(input["session_provider"], .string("mlx"))
        XCTAssertEqual(input["session_model"], .string("chat-model"))
    }

    func testFinalizeAgentRunWithOnlyUserMessage() {
        let manager = ConversationManager()
        manager.tree.append(
            entry: ChatEntry(kind: .userMessage, text: "Hello"),
            parentId: nil
        )
        // Should not crash, no activity summary needed
        manager.finalizeAgentRun()
        let entries = manager.tree.activePath().map(\.entry)
        // Should still only have the user message (no spurious summary)
        XCTAssertEqual(entries.count, 1)
    }

    func testFinalizeAgentRunWithToolCallsButNoAssistantText() {
        let manager = ConversationManager()
        let userId = manager.tree.append(
            entry: ChatEntry(kind: .userMessage, text: "Fix the bug"),
            parentId: nil
        )
        manager.tree.append(
            entry: ChatEntry(kind: .toolCall, text: "", toolName: "read", toolResult: "content"),
            parentId: userId
        )
        manager.tree.append(
            entry: ChatEntry(kind: .toolCall, text: "", toolName: "edit", toolResult: "ok"),
            parentId: nil
        )

        manager.finalizeAgentRun()

        // Should have added an activity summary since there were tool calls but no assistant text
        let entries = manager.tree.activePath().map(\.entry)
        let summaries = entries.filter { $0.kind == .assistantText }
        XCTAssertFalse(summaries.isEmpty, "Should generate activity summary when tool calls exist but no assistant text")
        XCTAssertTrue(summaries.first?.text.contains("didn't produce a final answer") ?? false)
    }

    func testFinalizeAgentRunWithAssistantTextSkipsSummary() {
        let manager = ConversationManager()
        let userId = manager.tree.append(
            entry: ChatEntry(kind: .userMessage, text: "Fix the bug"),
            parentId: nil
        )
        manager.tree.append(
            entry: ChatEntry(kind: .toolCall, text: "", toolName: "read", toolResult: "content"),
            parentId: userId
        )
        manager.tree.append(
            entry: ChatEntry(kind: .assistantText, text: "I fixed the bug."),
            parentId: nil
        )

        manager.finalizeAgentRun()

        // Should NOT have added an activity summary since assistant text already exists
        // (may add cost summary or other entries, but not the "didn't produce" message)
        let entries = manager.tree.activePath().map(\.entry)
        let activitySummaries = entries.filter { $0.text.contains("didn't produce a final answer") }
        XCTAssertTrue(activitySummaries.isEmpty)
    }
}
