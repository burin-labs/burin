import Dispatch
import AcceptanceSupport
import XCTest
@testable import BurinApp

@MainActor
final class IDEAgentDelegateConversationLogTests: XCTestCase {
    func testFinishedTurnLogsFlushedRepliesAndRedactedToolResultExactlyOnce() async throws {
        let root = try temporaryProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ConversationLogService()
        let context = try XCTUnwrap(service.bindConversation(
            id: UUID().uuidString, projectRoot: root.path, initialMessage: "Explain the file"
        ))
        let user = ChatEntry(kind: .userMessage, text: "Explain the file")
        service.appendEntry(user, to: context)
        let tree = ConversationTree()
        tree.append(entry: user, parentId: nil)
        let delegate = IDEAgentDelegate(tree: tree, conversationLogService: service, conversationLogContext: context)

        let first = delegate.agentDidCreateTextNode()
        delegate.agentDidReceiveTextDelta("I will read it.", nodeId: first)
        delegate.agentDidFinishTextNode(first)
        let tool = delegate.agentDidCreateToolNode(name: "read")
        delegate.agentDidCompleteToolInput(
            id: "read-1", name: "read",
            input: ["path": "billing.py", "api_key": "log-input-canary"], nodeId: tool
        )
        delegate.agentDidFinishToolCall(
            id: "read-1", name: "read", result: "Result API_KEY=log-result-canary",
            isError: false, nodeId: tool
        )
        let final = delegate.agentDidCreateTextNode()
        delegate.agentDidReceiveTextDelta("Due today is ", nodeId: final)
        delegate.agentDidReceiveTextDelta("excluded.", nodeId: final)
        delegate.agentDidComplete(summary: nil)
        delegate.agentDidFinishTextNode(final)
        delegate.agentDidComplete(summary: nil)
        await queuedUpdatesFinished()

        let text = try logText(root)
        XCTAssertEqual(text.components(separatedBy: "## User").count - 1, 1)
        XCTAssertEqual(text.components(separatedBy: "## Assistant").count - 1, 2)
        XCTAssertEqual(text.components(separatedBy: "### Tool: read").count - 1, 1)
        XCTAssertEqual(text.components(separatedBy: "Due today is excluded.").count - 1, 1)
        XCTAssertTrue(text.contains("I will read it."))
        XCTAssertTrue(text.contains("billing.py"))
        XCTAssertTrue(text.contains("Result API_KEY=[redacted]"))
        XCTAssertFalse(text.contains("log-input-canary"))
        XCTAssertFalse(text.contains("log-result-canary"))
        let reply = try XCTUnwrap(text.range(of: "I will read it."))
        let result = try XCTUnwrap(text.range(of: "### Tool: read"))
        let answer = try XCTUnwrap(text.range(of: "Due today is excluded."))
        XCTAssertLessThan(reply.lowerBound, result.lowerBound)
        XCTAssertLessThan(result.lowerBound, answer.lowerBound)
    }

    func testTurnKeepsItsLogDestinationWhenAnotherConversationStarts() async throws {
        let firstRoot = try temporaryProject()
        let secondRoot = try temporaryProject()
        defer {
            try? FileManager.default.removeItem(at: firstRoot)
            try? FileManager.default.removeItem(at: secondRoot)
        }
        let service = ConversationLogService()
        let firstContext = try XCTUnwrap(service.bindConversation(
            id: UUID().uuidString, projectRoot: firstRoot.path, initialMessage: "First conversation"
        ))
        let first = IDEAgentDelegate(tree: ConversationTree(), conversationLogService: service, conversationLogContext: firstContext)
        let firstNode = first.agentDidCreateTextNode()
        first.agentDidReceiveTextDelta("First conversation answer", nodeId: firstNode)

        let secondContext = try XCTUnwrap(service.bindConversation(
            id: UUID().uuidString, projectRoot: secondRoot.path, initialMessage: "Second conversation"
        ))
        let second = IDEAgentDelegate(tree: ConversationTree(), conversationLogService: service, conversationLogContext: secondContext)
        let secondNode = second.agentDidCreateTextNode()
        second.agentDidReceiveTextDelta("Second conversation answer", nodeId: secondNode)
        first.agentDidComplete(summary: nil)
        second.agentDidComplete(summary: nil)
        await queuedUpdatesFinished()

        let firstText = try logText(firstRoot)
        let secondText = try logText(secondRoot)
        XCTAssertTrue(firstText.contains("First conversation answer"))
        XCTAssertFalse(firstText.contains("Second conversation answer"))
        XCTAssertTrue(secondText.contains("Second conversation answer"))
        XCTAssertFalse(secondText.contains("First conversation answer"))
    }

    func testFailureAndCancellationKeepPartialRepliesAndToolFailures() async throws {
        for cancelled in [false, true] {
            let root = try temporaryProject()
            defer { try? FileManager.default.removeItem(at: root) }
            let service = ConversationLogService()
            let context = try XCTUnwrap(service.bindConversation(
                id: UUID().uuidString, projectRoot: root.path, initialMessage: "Inspect failure"
            ))
            let delegate = IDEAgentDelegate(tree: ConversationTree(), conversationLogService: service, conversationLogContext: context)
            let text = delegate.agentDidCreateTextNode()
            delegate.agentDidReceiveTextDelta("Partial reply", nodeId: text)
            let tool = delegate.agentDidCreateToolNode(name: "run")
            delegate.agentDidFinishToolCall(
                id: "failed-1", name: "run", result: "Command failed", isError: true, nodeId: tool
            )
            if cancelled {
                delegate.agentDidCancel()
            } else {
                delegate.agentDidFail(error: "Fixture failure")
            }
            await queuedUpdatesFinished()

            let contents = try logText(root)
            XCTAssertTrue(contents.contains("Partial reply"))
            XCTAssertTrue(contents.contains("Command failed"))
            XCTAssertTrue(contents.contains(cancelled ? "Agent run cancelled." : "Fixture failure"))
        }
    }

    func testSavedConversationReturnsToItsOwnLogAfterAnotherChat() async throws {
        let root = try temporaryProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ConversationLogService()
        let manager = try conversationManager(root)
        let firstID = UUID()
        let secondID = UUID()
        let firstUser = ChatEntry(kind: .userMessage, text: "A first question")
        manager.entries = [firstUser]
        manager.restoreCanonicalTranscript(manager.entries, sessionID: nil, conversationID: firstID)
        let first = IDEAgentDelegate(manager: manager, conversationLogService: service)
        let firstReply = first.agentDidCreateTextNode()
        first.agentDidReceiveTextDelta("A first answer", nodeId: firstReply)
        first.agentDidComplete(summary: nil)
        await queuedUpdatesFinished()
        let savedFirst = manager.entries

        manager.clearConversation()
        manager.entries = [ChatEntry(kind: .userMessage, text: "B question")]
        manager.restoreCanonicalTranscript(manager.entries, sessionID: nil, conversationID: secondID)
        let second = IDEAgentDelegate(manager: manager, conversationLogService: service)
        let secondReply = second.agentDidCreateTextNode()
        second.agentDidReceiveTextDelta("B answer", nodeId: secondReply)
        second.agentDidComplete(summary: nil)
        await queuedUpdatesFinished()

        manager.clearConversation()
        manager.entries = savedFirst
        manager.restoreCanonicalTranscript(savedFirst, sessionID: nil, conversationID: firstID)
        let followup = ChatEntry(kind: .userMessage, text: "A followup question")
        manager.tree.append(entry: followup, parentId: nil)
        manager.appendConversationLogEntry(followup)
        let resumed = IDEAgentDelegate(manager: manager, conversationLogService: service)
        let reply = resumed.agentDidCreateTextNode()
        resumed.agentDidReceiveTextDelta("A followup answer", nodeId: reply)
        resumed.agentDidComplete(summary: nil)
        await queuedUpdatesFinished()

        let firstText = try logText(root, id: firstID.uuidString)
        let secondText = try logText(root, id: secondID.uuidString)
        XCTAssertTrue(firstText.contains("A first answer"))
        XCTAssertTrue(firstText.contains("A followup question"))
        XCTAssertTrue(firstText.contains("A followup answer"))
        XCTAssertFalse(firstText.contains("B answer"))
        XCTAssertTrue(secondText.contains("B answer"))
        XCTAssertFalse(secondText.contains("A followup"))
        XCTAssertEqual(firstText.components(separatedBy: "A first answer").count - 1, 1)
    }

    func testFreshServiceResumesCanonicalLogWithoutOverwritingEarlierReply() async throws {
        let root = try temporaryProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString
        let user = ChatEntry(kind: .userMessage, text: "Original question")
        let oldAnswer = ChatEntry(kind: .assistantText, text: "Earlier answer")
        let original = ConversationLogService()
        _ = try XCTUnwrap(original.bindConversation(
            id: id, projectRoot: root.path, initialMessage: user.text, seedEntries: [user, oldAnswer]
        ))

        let service = ConversationLogService()
        let manager = try conversationManager(root)
        manager.entries = [user, oldAnswer]
        manager.restoreCanonicalTranscript(manager.entries, sessionID: id)
        let delegate = IDEAgentDelegate(manager: manager, conversationLogService: service)
        let reply = delegate.agentDidCreateTextNode()
        delegate.agentDidReceiveTextDelta("Answer after restart", nodeId: reply)
        delegate.agentDidComplete(summary: nil)
        await queuedUpdatesFinished()

        let contents = try logText(root, id: id)
        XCTAssertTrue(contents.contains("Answer after restart"))
        XCTAssertEqual(contents.components(separatedBy: "Earlier answer").count - 1, 1)
    }

    func testManagerStopSavesVisibleAndBufferedReplyBeforeRejectingLateCallbacks() async throws {
        let root = try temporaryProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = try conversationManager(root)
        let service = ConversationLogService()
        let id = UUID()
        manager.entries = [ChatEntry(kind: .userMessage, text: "Stop this answer")]
        manager.restoreCanonicalTranscript(manager.entries, sessionID: nil, conversationID: id)
        let delegate = IDEAgentDelegate(manager: manager, conversationLogService: service)
        manager.isProcessing = true
        let node = delegate.agentDidCreateTextNode()
        delegate.agentDidReceiveTextDelta("Visible partial", nodeId: node)
        await queuedUpdatesFinished()
        delegate.flushPendingStreamingUpdatesForTests()
        XCTAssertEqual(manager.tree.nodes[node]?.entry.text, "Visible partial")
        delegate.agentDidReceiveTextDelta(" and buffered", nodeId: node)
        let generation = manager.executionGeneration

        XCTAssertTrue(manager.cancelCurrentOperation(ifExecutionID: generation))
        XCTAssertNotEqual(manager.executionGeneration, generation)
        let stopped = try logText(root, id: id.uuidString)
        XCTAssertEqual(stopped.components(separatedBy: "Visible partial and buffered").count - 1, 1)
        delegate.agentDidReceiveTextDelta(" stale content", nodeId: node)
        delegate.agentDidFinishTextNode(node)
        delegate.agentDidCancel()
        await queuedUpdatesFinished()
        XCTAssertEqual(try logText(root, id: id.uuidString), stopped)
        XCTAssertEqual(manager.tree.nodes[node]?.entry.text, "Visible partial and buffered")
        XCTAssertFalse(manager.isProcessing)
    }

    func testClearAndSwitchSaveStoppedReplyOnlyInItsOriginalLog() async throws {
        for restoring in [false, true] {
            let root = try temporaryProject()
            defer { try? FileManager.default.removeItem(at: root) }
            let manager = try conversationManager(root)
            let service = ConversationLogService()
            let firstID = UUID()
            manager.entries = [ChatEntry(kind: .userMessage, text: "Old question")]
            manager.restoreCanonicalTranscript(manager.entries, sessionID: nil, conversationID: firstID)
            let old = IDEAgentDelegate(manager: manager, conversationLogService: service)
            manager.isProcessing = true
            let node = old.agentDidCreateTextNode()
            old.agentDidReceiveTextDelta("Old partial answer", nodeId: node)
            await queuedUpdatesFinished()
            old.flushPendingStreamingUpdatesForTests()
            XCTAssertEqual(manager.tree.nodes[node]?.entry.text, "Old partial answer")

            manager.clearConversation()
            manager.entries = [ChatEntry(kind: .userMessage, text: "New question")]
            let secondID = restoring ? UUID() : manager.draftConversationID
            if restoring {
                manager.restoreCanonicalTranscript(manager.entries, sessionID: nil, conversationID: secondID)
            }
            let next = IDEAgentDelegate(manager: manager, conversationLogService: service)
            old.agentDidReceiveTextDelta(" stale content", nodeId: node)
            old.agentDidCancel()
            let reply = next.agentDidCreateTextNode()
            next.agentDidReceiveTextDelta("New answer", nodeId: reply)
            next.agentDidComplete(summary: nil)
            await queuedUpdatesFinished()

            let firstText = try logText(root, id: firstID.uuidString)
            let secondText = try logText(root, id: secondID.uuidString)
            XCTAssertEqual(firstText.components(separatedBy: "Old partial answer").count - 1, 1)
            XCTAssertFalse(firstText.contains("New answer"))
            XCTAssertTrue(secondText.contains("New answer"))
            XCTAssertFalse(secondText.contains("Old partial answer"))
            XCTAssertFalse(firstText.contains("stale content"))
            XCTAssertFalse(secondText.contains("stale content"))
            XCTAssertNil(manager.tree.nodes[node])
        }
    }

    private func conversationManager(_ root: URL) throws -> ConversationManager {
        let defaults = try XCTUnwrap(TestUserDefaults.suite("ConversationLog-\(UUID())"))
        let manager = ConversationManager(defaults: defaults, workspaceSideEffectsEnabled: false)
        manager.projectRoot = root.path
        manager.usesChatHistorySessionGoal = false
        return manager
    }

    private func logText(_ root: URL, id: String) throws -> String {
        let path = root.appendingPathComponent(".burin/logs/\(id.lowercased()).md")
        return try String(contentsOf: path, encoding: .utf8)
    }

    private func temporaryProject() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-delegate-log-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func logText(_ root: URL) throws -> String {
        let logs = try FileManager.default.contentsOfDirectory(
            at: root.appendingPathComponent(".burin/logs"), includingPropertiesForKeys: nil
        )
        XCTAssertEqual(logs.count, 1)
        return try String(contentsOf: XCTUnwrap(logs.first), encoding: .utf8)
    }

    private func queuedUpdatesFinished() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
