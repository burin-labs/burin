import XCTest
@testable import BurinApp

@MainActor
final class ConversationPersistenceTests: XCTestCase {

    // MARK: - SavedConversation Serialization

    func testSavedConversationRoundTrip() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let conv = SavedConversation(
            id: UUID(),
            title: "Test conversation",
            messages: [
                SavedMessage(kind: "user", text: "Hello", toolName: nil, toolInput: nil, toolInputJson: nil, toolResult: nil, isToolError: false, timestamp: Date()),
                SavedMessage(kind: "assistant", text: "Hi there!", toolName: nil, toolInput: nil, toolInputJson: nil, toolResult: nil, isToolError: false, timestamp: Date()),
                SavedMessage(kind: "tool", text: "", toolName: "read_file", toolInput: "main.swift", toolInputJson: "{\"path\":\"main.swift\"}", toolResult: "func main() {}", isToolError: false, timestamp: Date())
            ],
            createdAt: Date(),
            updatedAt: Date(),
            tokenCount: 5000,
            lastRunRecordPath: ".harn-runs/test.json",
            children: [
                SubagentHandle(
                    handle: "worker-child",
                    childSessionId: "session-child",
                    status: .suspended,
                    summary: "reviewer"
                )
            ],
            history: SavedConversationHistory(
                source: .harnProjection,
                harnSessionId: "harn-session-1",
                workspaceRoot: "/tmp/project",
                lastHarnEventId: "event_1",
                projectionPrefixHash: "sha256:abc"
            )
        )

        let data = try encoder.encode(conv)
        let decoded = try decoder.decode(SavedConversation.self, from: data)

        XCTAssertEqual(decoded.id, conv.id)
        XCTAssertEqual(decoded.title, "Test conversation")
        XCTAssertEqual(decoded.tokenCount, 5000)
        XCTAssertEqual(decoded.messages.count, 3)
        XCTAssertEqual(decoded.messages[0].kind, "user")
        XCTAssertEqual(decoded.messages[1].kind, "assistant")
        XCTAssertEqual(decoded.messages[2].kind, "tool")
        XCTAssertEqual(decoded.messages[2].toolName, "read_file")
        XCTAssertEqual(decoded.messages[2].toolInputJson, "{\"path\":\"main.swift\"}")
        XCTAssertEqual(decoded.messages[2].toolResult, "func main() {}")
        XCTAssertEqual(decoded.lastRunRecordPath, ".harn-runs/test.json")
        XCTAssertEqual(decoded.history.source, .harnProjection)
        XCTAssertEqual(decoded.history.harnSessionId, "harn-session-1")
        XCTAssertEqual(decoded.history.workspaceRoot, "/tmp/project")
        XCTAssertEqual(decoded.history.lastHarnEventId, "event_1")
        XCTAssertEqual(decoded.history.projectionPrefixHash, "sha256:abc")
        XCTAssertEqual(decoded.children?.map(\.handle), ["worker-child"])
    }

    func testSavedConversationDecodesMissingHistoryAsLegacyLocal() throws {
        let id = UUID()
        let json = """
        {
          "id": "\(id.uuidString)",
          "title": "Old IDE chat",
          "messages": [],
          "createdAt": "2026-05-01T10:00:00Z",
          "updatedAt": "2026-05-01T10:05:00Z",
          "tokenCount": 0
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let decoded = try decoder.decode(SavedConversation.self, from: Data(json.utf8))

        XCTAssertEqual(decoded.history, .legacyLocal())
    }

    func testCreateConversationMarksCurrentSchemaLocalSnapshot() async throws {
        let root = NSTemporaryDirectory() + "burin-current-history-\(UUID().uuidString)"
        let conversationsDir = root + "/.burin/conversations"
        try FileManager.default.createDirectory(
            atPath: conversationsDir,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(atPath: root) }

        let service = ChatHistoryService(projectRoot: root)
        await service.load()
        let id = service.createConversation(title: "Current chat")
        defer { service.deleteConversation(id: id) }

        let history = try XCTUnwrap(service.conversation(id: id)?.history)
        XCTAssertEqual(history.source, .localCache)
        XCTAssertEqual(history.harnSessionId, id.uuidString)
        XCTAssertEqual(history.workspaceRoot, root)
        XCTAssertEqual(history.cacheSchemaVersion, SavedConversationHistory.currentCacheSchemaVersion)
        XCTAssertEqual(history.displayLabel, "Local snapshot")
    }

    // MARK: - MessageHistory Preservation

    // MARK: - Conversation Entry Restoration

    func testEntryRestorationPreservesToolFields() {
        let service = ChatHistoryService(projectRoot: nil)
        let id = service.createConversation(title: "Tool test")

        let entries: [ChatEntry] = [
            ChatEntry(kind: .userMessage, text: "Edit the file"),
            {
                var e = ChatEntry(kind: .toolCall, text: "")
                e.toolName = "edit_file"
                e.toolInput = "main.swift"
                e.toolInputJson = "{\"path\":\"main.swift\",\"old_string\":\"hello\",\"new_string\":\"world\"}"
                e.toolResult = "File edited successfully"
                e.isToolError = false
                return e
            }(),
            ChatEntry(kind: .assistantText, text: "Done editing.")
        ]

        service.saveEntriesImmediately(
            entries,
            for: id,
            tokenCount: 3000
        )

        let restored = service.restoreEntries(for: id)
        XCTAssertEqual(restored.count, 3)

        XCTAssertEqual(restored[0].kind, .userMessage)
        XCTAssertEqual(restored[0].text, "Edit the file")

        XCTAssertEqual(restored[1].kind, .toolCall)
        XCTAssertEqual(restored[1].toolName, "edit_file")
        XCTAssertEqual(restored[1].toolInput, "main.swift")
        XCTAssertEqual(restored[1].toolInputJson, "{\"path\":\"main.swift\",\"old_string\":\"hello\",\"new_string\":\"world\"}")
        XCTAssertEqual(restored[1].toolResult, "File edited successfully")
        XCTAssertFalse(restored[1].isToolError)

        XCTAssertEqual(restored[2].kind, .assistantText)
        XCTAssertEqual(restored[2].text, "Done editing.")

        // Cleanup
        service.deleteConversation(id: id)
    }

    func testSaveEntriesPersistsCheckpointChildren() {
        let service = ChatHistoryService(projectRoot: nil)
        let id = service.createConversation(title: "Child checkpoint test")
        let children = [
            SubagentHandle(
                handle: "worker-child",
                childSessionId: "session-child",
                status: .suspended,
                summary: "reviewer"
            )
        ]

        service.saveEntriesImmediately(
            [ChatEntry(kind: .userMessage, text: "Test")],
            for: id,
            children: children
        )

        XCTAssertEqual(service.conversation(id: id)?.children, children)

        service.forgetChildHandle(for: id, handle: "worker-child")
        XCTAssertNil(service.conversation(id: id)?.children)

        service.deleteConversation(id: id)
    }

    // MARK: - Conversation List Sorting

    func testConversationsAreSortedByDate() {
        let service = ChatHistoryService(projectRoot: nil)

        let id1 = service.createConversation(title: "First")
        let id2 = service.createConversation(title: "Second")

        // Second should be first (most recent)
        XCTAssertEqual(service.conversations.first?.id, id2)

        // Cleanup
        service.deleteConversation(id: id1)
        service.deleteConversation(id: id2)
    }

    // MARK: - Resume Detection

    func testResumeDetectionForRecentConversation() {
        let service = ChatHistoryService(projectRoot: nil)

        let id = service.createConversation(title: "Recent")

        // Add entries and a Harn run record so the conversation is resumable
        let entries = [ChatEntry(kind: .userMessage, text: "Test")]
        service.saveEntriesImmediately(
            entries,
            for: id,
            lastRunRecordPath: ".harn-runs/recent.json"
        )

        // The conversation was just created (< 24 hours old), has messages and a run record
        let conv = service.conversations.first(where: { $0.id == id })
        XCTAssertNotNil(conv)
        XCTAssertFalse(conv!.messages.isEmpty)
        XCTAssertEqual(conv!.lastRunRecordPath, ".harn-runs/recent.json")

        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        XCTAssertTrue(conv!.updatedAt > cutoff)

        // Cleanup
        service.deleteConversation(id: id)
    }

    // MARK: - Auto-Title

    func testDoesNotAutoTitleFromFirstUserMessageOnly() {
        let service = ChatHistoryService(projectRoot: nil)
        let id = service.createConversation(title: "New chat")

        let entries = [
            ChatEntry(kind: .userMessage, text: "How do I implement a binary search tree in Swift?")
        ]
        service.saveEntriesImmediately(entries, for: id)

        let conv = service.conversations.first(where: { $0.id == id })
        XCTAssertEqual(conv?.title, "New chat")

        service.deleteConversation(id: id)
    }

    // MARK: - Flush Pending Save

    func testFlushPendingSaveDoesNotCrash() {
        let service = ChatHistoryService(projectRoot: nil)
        // Should be a no-op when nothing is pending
        service.flushPendingSave()
    }
}
