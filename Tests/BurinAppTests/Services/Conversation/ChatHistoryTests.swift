import CSQLite
import XCTest
import BurinCore
import AcceptanceSupport
@testable import BurinApp

@MainActor
final class ChatHistoryTests: XCTestCase {
    private var tempProjectRoot: URL?
    /// Held here: a project lives only while something uses it.
    private var project: ProjectServices!

    override func tearDown() async throws {
        if let tempProjectRoot {
            try? FileManager.default.removeItem(at: tempProjectRoot)
        }
        tempProjectRoot = nil
        project = nil
        try await super.tearDown()
    }

    func testCreateConversation() {
        let service = ChatHistoryService(projectRoot: nil)
        let id = service.createConversation(title: "Test Chat")
        XCTAssertEqual(service.activeConversationId, id)
        XCTAssertTrue(service.conversations.contains(where: { $0.id == id }))
        // Cleanup
        service.deleteConversation(id: id)
    }

    func testDeleteConversation() {
        let service = ChatHistoryService(projectRoot: nil)
        let id = service.createConversation(title: "To Delete")
        service.deleteConversation(id: id)
        XCTAssertFalse(service.conversations.contains(where: { $0.id == id }))
    }

    func testRenameConversation() {
        let service = ChatHistoryService(projectRoot: nil)
        let id = service.createConversation(title: "Old Name")
        service.renameConversation(id: id, title: "New Name")
        XCTAssertEqual(service.conversations.first(where: { $0.id == id })?.title, "New Name")
        service.deleteConversation(id: id)
    }

    func testSavedMessageRoundTrip() throws {
        let messageId = UUID()
        let msg = SavedMessage(
            id: messageId,
            kind: "user",
            text: "Hello world",
            toolName: nil,
            toolInput: nil,
            toolInputJson: nil,
            toolResult: nil,
            isToolError: false,
            timestamp: Date(),
            historyAnchor: HarnHistoryAnchor(sessionId: "saved-session", sourceEventId: "acknowledged-source"),
            callerMessageId: "caller-message",
            userTurnContent: UserTurnContent(prompt: "assembled prompt", attachments: [.dict([
                "type": .string("resource"), "resource": .dict(["uri": .string("burin-attachment://saved"), "text": .string("drawing")])
            ])])
        )
        let data = try JSONEncoder().encode(msg)
        let decoded = try JSONDecoder().decode(SavedMessage.self, from: data)
        XCTAssertEqual(decoded.id, messageId)
        XCTAssertEqual(decoded.kind, "user")
        XCTAssertEqual(decoded.text, "Hello world")
        XCTAssertEqual(decoded.callerMessageId, "caller-message")
        XCTAssertEqual(decoded.historyAnchor, msg.historyAnchor)
        XCTAssertEqual(decoded.userTurnContent, msg.userTurnContent)
    }

    func testConfigureProjectsCanonicalMetadataAndProjectsHarnTimelineNodes() async throws {
        let projectRoot = try makeCanonicalSessionProjectRoot()
        let database = try openCanonicalSessionDatabase(at: projectRoot)
        defer { sqlite3_close(database) }
        let seededAtMilliseconds = try seedCanonicalSessionDatabase(database, projectRoot: projectRoot)
        XCTAssertEqual(
            try HarnCanonicalSessionStore(projectRoot: projectRoot).listSessions().map(\.id),
            ["session-native"]
        )

        let service = await loadChatsAnsweredOnlyByTheTest(at: projectRoot)

        let conversation = try XCTUnwrap(service.conversations.first)
        XCTAssertEqual(conversation.history.harnSessionId, "session-native")
        XCTAssertEqual(service.activeCanonicalSessionID(), "session-native")
        XCTAssertNotEqual(service.activeConversationId?.uuidString, "session-native")
        XCTAssertEqual(conversation.parentSessionId, "session-parent")
        XCTAssertEqual(conversation.sessionType, "subagent")
        XCTAssertEqual(conversation.model, "gpt-5.4")
        XCTAssertEqual(conversation.costUSDMicros, 2500)
        XCTAssertEqual(
            conversation.updatedAt.timeIntervalSince1970,
            Double(seededAtMilliseconds) / 1000,
            accuracy: 0.001
        )
        let golden = try loadSessionTimelineGoldenFixture()
        let messages = service.savedMessages(from: golden.nodes)
        XCTAssertEqual(messages.map(\.kind), ["user", "assistant", "tool", "thinking"])
        XCTAssertEqual(
            messages.map(\.canonicalStatus),
            ["completed", "completed", "completed", "completed"]
        )
        XCTAssertEqual(
            messages[2].canonicalNodeId,
            "session:session-golden:run:run-1:turn:turn-1:tool:tool-1"
        )
        XCTAssertEqual(messages[2].toolName, "read_file")
        XCTAssertEqual(messages[2].toolResult, "contents")
        XCTAssertEqual(messages[3].text, "completed")
    }

}

extension ChatHistoryTests {
    func testCanonicalHydrationDisplaysTimelineWhenBoundaryRequestFails() async throws {
        let projectRoot = try makeCanonicalSessionProjectRoot()
        let database = try openCanonicalSessionDatabase(at: projectRoot)
        defer { sqlite3_close(database) }
        _ = try seedCanonicalSessionDatabase(database, projectRoot: projectRoot)
        let service = await loadChatsAnsweredOnlyByTheTest(at: projectRoot)
        let selected = service.activeConversationId
        let golden = try loadSessionTimelineGoldenFixture()
        let stub = CanonicalHydrationHTTPClient(timeline: try JSONEncoder().encode(golden), history: service)
        let client = LocalAgentServerClient(baseURL: URL(string: "http://localhost.invalid")!, httpClient: stub)

        await service.hydrateCanonicalSessionTimelines(client: client, projectRoot: projectRoot.path)

        XCTAssertEqual(stub.paths, [
            "/v1/session-store/sessions/session-native/timeline",
            "/v1/session-store/sessions/session-native/boundaries"
        ], "both the known nonempty timeline and failing boundary request must be reached")
        XCTAssertTrue(stub.timelineVisibleAtBoundaryRequest,
                      "the transcript must display before the optional metadata request completes")
        let messages = try XCTUnwrap(service.conversations.first?.messages)
        XCTAssertEqual(messages.map(\.canonicalNodeId), golden.nodes.map { Optional($0.id) })
        XCTAssertEqual(messages.map(\.text), service.savedMessages(from: golden.nodes).map(\.text))
        XCTAssertFalse(messages.isEmpty)
        XCTAssertTrue(messages.allSatisfy { $0.historyAnchor == nil },
                      "missing boundary authority must disable rewind without hiding the transcript")
        XCTAssertEqual(service.activeConversationId, selected)
        XCTAssertEqual(service.activeCanonicalSessionID(), "session-native")
    }

    func testMountedNativePaneDisplaysLateCanonicalHydration() async throws {
        let projectRoot = try makeCanonicalSessionProjectRoot()
        let database = try openCanonicalSessionDatabase(at: projectRoot)
        defer { sqlite3_close(database) }
        _ = try seedCanonicalSessionDatabase(database, projectRoot: projectRoot)
        let service = await loadChatsAnsweredOnlyByTheTest(at: projectRoot)
        let selected = try XCTUnwrap(service.activeConversationId)
        XCTAssertTrue(service.restoreEntries(for: selected).isEmpty)
        let pane = try CanonicalHydrationPane(projectRoot: projectRoot.path)
        defer { pane.close() }
        let manager = pane.manager
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(manager.entries.isEmpty)
        let golden = try loadSessionTimelineGoldenFixture()
        let stub = CanonicalHydrationHTTPClient(timeline: try JSONEncoder().encode(golden))
        let client = LocalAgentServerClient(baseURL: URL(string: "http://localhost.invalid")!, httpClient: stub)

        await service.hydrateCanonicalSessionTimelines(client: client, projectRoot: projectRoot.path)
        let deadline = Date().addingTimeInterval(5)
        while manager.entries.isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(stub.paths.count, 2)
        XCTAssertEqual(service.conversations.first?.messages.count, golden.nodes.count)
        XCTAssertEqual(manager.entries.map(\.text), service.restoreEntries(for: selected).map(\.text),
                       "a mounted Native pane must receive hydration without a count or selection change")
        XCTAssertEqual(manager.entries.count, 4)
        XCTAssertEqual(service.activeConversationId, selected)
    }

    func testMountedNativePaneReceivesDelayedValidatedRewindAuthority() async throws {
        try await verifyMountedCanonicalAuthority(duringLiveTurn: false)
    }

    func testMountedNativePaneReceivesAuthorityDuringLiveTurn() async throws {
        try await verifyMountedCanonicalAuthority(duringLiveTurn: true)
    }

    private func verifyMountedCanonicalAuthority(duringLiveTurn: Bool) async throws {
        let projectRoot = try makeCanonicalSessionProjectRoot()
        let database = try openCanonicalSessionDatabase(at: projectRoot)
        defer { sqlite3_close(database) }
        _ = try seedCanonicalSessionDatabase(database, projectRoot: projectRoot)
        let service = await loadChatsAnsweredOnlyByTheTest(at: projectRoot)
        let caller = UUID()
        let anchor = HarnHistoryAnchor(sessionId: "session-native", sourceEventId: "acknowledged-source")
        var golden = try loadSessionTimelineGoldenFixture()
        golden.nodes[0].links = try JSONDecoder().decode([HarnSessionTimelineLink].self, from: Data(
            "[{\"kind\":\"message\",\"targetId\":\"\(caller.uuidString)\"},{\"kind\":\"source_event\",\"targetId\":\"acknowledged-source\"}]".utf8))
        let boundary = #"{"schema":"harn.canonical_session_boundary.v1","session_id":"session-native"}"#
        let boundaries = Data("{\"tip\":\(boundary),\"positions\":[{\"source_event_id\":\"acknowledged-source\",\"origin_session_id\":\"session-native\",\"before_boundary\":\(boundary),\"boundary\":\(boundary)}]}".utf8)
        let pane = try CanonicalHydrationPane(projectRoot: projectRoot.path)
        defer { pane.close() }
        let manager = pane.manager
        manager.workspaceCheckpointRunner = { action, _ in
            guard case .plan(let boundaryId) = action else { throw CancellationError() }
            return .planned(HarnWorkspaceCheckpointPlan(boundaryId: boundaryId, entries: [], irreversible: []))
        }
        try await Task.sleep(for: .milliseconds(100))
        let stub = CanonicalHydrationHTTPClient(timeline: try JSONEncoder().encode(golden), boundaries: boundaries) {
            XCTAssertEqual(manager.entries.count, 4, "the open pane must display history before metadata returns")
            XCTAssertNil(manager.entries.first?.historyAnchor, "caller UUID alone must not authorize rewind")
            if duringLiveTurn {
                manager.isProcessing = true
                manager.entries.append(ChatEntry(kind: .userMessage, text: "newer live turn"))
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let client = LocalAgentServerClient(baseURL: URL(string: "http://localhost.invalid")!, httpClient: stub)
        await service.hydrateCanonicalSessionTimelines(client: client, projectRoot: projectRoot.path)
        XCTAssertEqual(stub.paths.count, 2)
        XCTAssertEqual(manager.entries.first?.historyAnchor, anchor)
        XCTAssertEqual(manager.entries.first?.callerMessageId, caller.uuidString)
        if duringLiveTurn {
            XCTAssertEqual(manager.entries.count, 5)
            XCTAssertEqual(manager.entries.last?.text, "newer live turn", "metadata must not replace live content")
        }
        manager.isProcessing = false
        await manager.prepareTurnRewind(entryId: try XCTUnwrap(manager.entries.first?.id))
        XCTAssertEqual(manager.pendingTurnRewindPreview?.boundaryId, caller.uuidString,
                       "the actual Native rewind action must reach the acknowledged message")
        if !duringLiveTurn {
            try await verifyCanonicalRefreshOrdering(manager, projectRoot: projectRoot, timeline: golden, boundaries: boundaries)
            try await verifyCanonicalAuthorityChanges(manager, projectRoot: projectRoot, timeline: golden, boundaries: boundaries)
            try await verifyPendingCanonicalFailure(manager, projectRoot: projectRoot, timeline: golden)
        }
    }

    private func verifyCanonicalRefreshOrdering(
        _ manager: ConversationManager, projectRoot: URL, timeline: HarnSessionTimelineSnapshot, boundaries: Data
    ) async throws {
        let service = manager.chatHistory
        let selected = try XCTUnwrap(service.activeConversationId)
        let checkpointID = try XCTUnwrap(manager.entries.first?.historyAnchor)
        let timelineData = try JSONEncoder().encode(timeline)
        await service.loadConversations()
        XCTAssertEqual(service.conversation(id: selected)?.messages.first?.historyAnchor, checkpointID,
                       "refreshing the session list must retain validated rows until their replacement arrives")
        let older = CanonicalHydrationHTTPClient(timeline: timelineData) {
            let newer = CanonicalHydrationHTTPClient(timeline: timelineData, boundaries: boundaries)
            let newerClient = LocalAgentServerClient(baseURL: URL(string: "http://localhost.invalid")!, httpClient: newer)
            await service.hydrateCanonicalSessionTimelines(client: newerClient, projectRoot: projectRoot.path)
            XCTAssertEqual(newer.paths.count, 2)
            XCTAssertEqual(manager.entries.first?.historyAnchor, checkpointID)
        }
        let olderClient = LocalAgentServerClient(baseURL: URL(string: "http://localhost.invalid")!, httpClient: older)
        await service.hydrateCanonicalSessionTimelines(client: olderClient, projectRoot: projectRoot.path)
        XCTAssertEqual(older.paths.count, 2)
        XCTAssertEqual(manager.entries.first?.historyAnchor, checkpointID,
                       "an older failed response must not withdraw a newer validated checkpoint")
    }

    private func verifyCanonicalAuthorityChanges(
        _ manager: ConversationManager, projectRoot: URL, timeline: HarnSessionTimelineSnapshot, boundaries: Data
    ) async throws {
        let service = manager.chatHistory
        let selected = try XCTUnwrap(service.activeConversationId)
        let checkpointID = try XCTUnwrap(manager.entries.first?.historyAnchor)
        let anchor = try XCTUnwrap(manager.entries.first?.historyAnchor)
        let caller = try XCTUnwrap(manager.entries.first?.callerMessageId)
        let timelineData = try JSONEncoder().encode(timeline)
        let history = try JSONDecoder().decode(HarnCanonicalHistoryBoundaries.self, from: boundaries)
        let tipData = try JSONEncoder().encode(history.tip)
        let tip = try XCTUnwrap(String(data: tipData, encoding: .utf8))
        let omitted = CanonicalHydrationHTTPClient(timeline: timelineData,
            boundaries: Data("{\"tip\":\(tip),\"positions\":[]}".utf8)) {
            XCTAssertEqual(manager.entries.first?.historyAnchor, checkpointID,
                           "authority remains unchanged until the replacement response arrives")
        }
        let omittedClient = LocalAgentServerClient(baseURL: URL(string: "http://localhost.invalid")!, httpClient: omitted)
        await service.hydrateCanonicalSessionTimelines(client: omittedClient, projectRoot: projectRoot.path)
        XCTAssertEqual(omitted.paths.count, 2)
        XCTAssertNil(manager.entries.first?.historyAnchor, "an authoritative omission must withdraw rewind")
        let valid = CanonicalHydrationHTTPClient(timeline: timelineData, boundaries: boundaries)
        let validClient = LocalAgentServerClient(baseURL: URL(string: "http://localhost.invalid")!, httpClient: valid)
        for changedField in ["node", "source", "caller"] {
            await service.hydrateCanonicalSessionTimelines(client: validClient, projectRoot: projectRoot.path)
            XCTAssertEqual(manager.entries.first?.historyAnchor, checkpointID)
            var changed = timeline
            if changedField == "node" { changed.nodes[0].id += ":different-projection" }
            let source = changedField == "source" ? "different-source" : anchor.sourceEventId
            let callerID = changedField == "caller" ? UUID().uuidString : caller
            changed.nodes[0].links = try JSONDecoder().decode([HarnSessionTimelineLink].self, from: Data(
                "[{\"kind\":\"message\",\"targetId\":\"\(callerID)\"},{\"kind\":\"source_event\",\"targetId\":\"\(source)\"}]".utf8))
            let changedStub = CanonicalHydrationHTTPClient(timeline: try JSONEncoder().encode(changed), boundaries: boundaries) {
                XCTAssertNil(service.conversation(id: selected)?.messages.first?.historyAnchor,
                             "a different \(changedField) must not inherit authority while loading")
                if changedField != "node" { XCTAssertNil(manager.entries.first?.historyAnchor) }
            }
            let changedClient = LocalAgentServerClient(baseURL: URL(string: "http://localhost.invalid")!, httpClient: changedStub)
            await service.hydrateCanonicalSessionTimelines(client: changedClient, projectRoot: projectRoot.path)
            XCTAssertEqual(changedStub.paths.count, 2)
            XCTAssertEqual(service.conversation(id: selected)?.messages.first?.historyAnchor,
                           changedField == "source" ? nil : checkpointID,
                           "only an authoritative response can associate a new projection with the same source")
        }
        await service.hydrateCanonicalSessionTimelines(client: validClient, projectRoot: projectRoot.path)
        XCTAssertEqual(manager.entries.first?.historyAnchor, checkpointID)
    }

    private func verifyPendingCanonicalFailure(
        _ manager: ConversationManager, projectRoot: URL, timeline: HarnSessionTimelineSnapshot
    ) async throws {
        let checkpointID = try XCTUnwrap(manager.entries.first?.historyAnchor)
        let anchor = try XCTUnwrap(manager.entries.first?.historyAnchor)
        let unavailable = CanonicalHydrationHTTPClient(timeline: try JSONEncoder().encode(timeline)) {
            XCTAssertEqual(manager.entries.first?.historyAnchor, anchor,
                           "a pending boundary response must not withdraw validated authority")
            XCTAssertEqual(manager.entries.first?.historyAnchor, checkpointID)
            await manager.prepareTurnRewind(entryId: try XCTUnwrap(manager.entries.first?.id))
            XCTAssertEqual(manager.pendingTurnRewindPreview?.boundaryId, manager.entries.first?.callerMessageId,
                           "refreshing history must not interrupt the Native rewind action")
        }
        let client = LocalAgentServerClient(baseURL: URL(string: "http://localhost.invalid")!, httpClient: unavailable)
        await manager.chatHistory.hydrateCanonicalSessionTimelines(client: client, projectRoot: projectRoot.path)
        XCTAssertEqual(unavailable.paths.count, 2, "idle timeline and unavailable boundary request must both fire")
        XCTAssertNil(manager.entries.first?.historyAnchor, "idle hydration must still withdraw unavailable rewind authority")
        await manager.prepareTurnRewind(entryId: try XCTUnwrap(manager.entries.first?.id))
        XCTAssertNil(manager.pendingTurnRewindPreview, "old history authority must not survive an idle refresh")
    }

    func testCanonicalHydrationPreservesLiveAndForeignPaneContext() async throws {
        let projectRoot = try makeCanonicalSessionProjectRoot()
        let database = try openCanonicalSessionDatabase(at: projectRoot)
        defer { sqlite3_close(database) }
        _ = try seedCanonicalSessionDatabase(database, projectRoot: projectRoot)
        let service = await loadChatsAnsweredOnlyByTheTest(at: projectRoot)
        let selected = try XCTUnwrap(service.activeConversationId)
        let suite = "CanonicalHydrationControls-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestUserDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = ConversationManager(defaults: defaults, workspaceSideEffectsEnabled: false)
        let golden = try loadSessionTimelineGoldenFixture()
        let stub = CanonicalHydrationHTTPClient(timeline: try JSONEncoder().encode(golden))
        let client = LocalAgentServerClient(baseURL: URL(string: "http://localhost.invalid")!, httpClient: stub)
        for control in ["processing", "foreign-project", "side-pane", "newer-entries", "stale-selection"] {
            manager.isProcessing = false
            manager.usesChatHistorySessionGoal = true
            manager.openProject(projectRoot.path)
            manager.projectRoot = projectRoot.path
            manager.entries = []
            service.activeConversationId = selected
            switch control {
            case "processing": manager.isProcessing = true
            case "foreign-project": manager.projectRoot = projectRoot.appendingPathComponent("other").path
            case "side-pane": manager.usesChatHistorySessionGoal = false
            case "newer-entries": manager.entries = [ChatEntry(kind: .userMessage, text: "newer local turn")]
            default: service.activeConversationId = nil
            }
            let expected = manager.entries.map(\.id)
            await service.hydrateCanonicalSessionTimelines(client: client, projectRoot: projectRoot.path)
            XCTAssertEqual(service.conversations.first?.messages.count, 4, "\(control): hydration must fire")
            XCTAssertEqual(manager.entries.map(\.id), expected, "\(control): preserve the live pane")
        }
        XCTAssertEqual(stub.paths.count, 10, "all five controls must reach both real HTTP adapter requests")
        service.activeConversationId = selected
    }

    func testCanonicalSourceIdentityRequiresAnAcknowledgedBoundaryAndSourceLink() throws {
        var node = try XCTUnwrap(loadSessionTimelineGoldenFixture().nodes.first)
        node.category = "message"
        node.references = try JSONDecoder().decode([HarnSessionTimelineReference].self, from: Data(
            #"[{"kind":"session_event","id":"saved-session","eventId":71}]"#.utf8
        ))
        var link = try JSONDecoder().decode(
            HarnSessionTimelineLink.self,
            from: Data(#"{"kind":"source_event","targetId":"opaque-acknowledged-source"}"#.utf8)
        )
        node.links = [link]
        let boundary = #"{"schema":"harn.canonical_session_boundary.v1","session_id":"saved-session"}"#
        let history = try JSONDecoder().decode(HarnCanonicalHistoryBoundaries.self, from: Data(
            "{\"tip\":\(boundary),\"positions\":[{\"source_event_id\":\"opaque-acknowledged-source\",\"origin_session_id\":\"saved-session\",\"before_boundary\":\(boundary),\"boundary\":\(boundary)}]}".utf8
        ))
        let service = ChatHistoryService(projectRoot: nil)
        XCTAssertNil(service.savedMessages(from: [node]).first?.historyAnchor,
                     "a timeline record reference alone cannot authorize canonical rewind")
        XCTAssertEqual(
            service.savedMessages(from: [node], history: history).first?.historyAnchor,
            HarnHistoryAnchor(sessionId: "saved-session", sourceEventId: "opaque-acknowledged-source")
        )
        link.kind = "source"
        node.links = [link]
        XCTAssertNil(service.savedMessages(from: [node], history: history).first?.historyAnchor)
    }

    func testCanonicalHistoryReloadPreservesActiveSourceWhenANewerForkSortsFirst() async throws {
        let projectRoot = try makeCanonicalSessionProjectRoot()
        let database = try openCanonicalSessionDatabase(at: projectRoot)
        defer { sqlite3_close(database) }
        let timestamp = try seedCanonicalSessionDatabase(database, projectRoot: projectRoot)
        let service = await loadChatsAnsweredOnlyByTheTest(at: projectRoot)
        let sourceId = try XCTUnwrap(service.activeConversationId)
        XCTAssertEqual(service.activeCanonicalSessionID(), "session-native")
        try execute(database, """
            INSERT INTO sessions VALUES (
                'session-new-fork', 'Rewind branch', '\(projectRoot.path)', 'gpt-5.4',
                'root', '\(projectRoot.path)', 'session-native',
                \(timestamp + 1000), \(timestamp + 1000), 'closed', 0, NULL, 0, 0, 0
            );
            """)

        // Canonical fork reloads this same product projection. Sorting a new
        // child first must not select it while its source is being rewound.
        await service.loadConversations()

        XCTAssertEqual(service.conversations.first?.history.harnSessionId, "session-new-fork")
        XCTAssertEqual(service.activeConversationId, sourceId)
        XCTAssertEqual(service.activeCanonicalSessionID(), "session-native")

        // Preserve only selections that still exist, never a deleted source.
        try execute(database, "DELETE FROM sessions WHERE id = 'session-native';")
        await service.loadConversations()
        XCTAssertEqual(service.activeCanonicalSessionID(), "session-new-fork")
    }

    func testCanonicalHydrationPreservesCallerIdentityAcrossForks() throws {
        var node = try XCTUnwrap(loadSessionTimelineGoldenFixture().nodes.first)
        let callerID = UUID()
        let messageLink = try JSONDecoder().decode(
            HarnSessionTimelineLink.self,
            from: Data("{\"kind\":\"message\",\"targetId\":\"\(callerID.uuidString)\"}".utf8)
        )
        node.links = [messageLink]
        let service = ChatHistoryService(projectRoot: nil)
        let original = try XCTUnwrap(service.savedMessages(from: [node]).first)
        XCTAssertEqual(original.callerMessageId, callerID.uuidString)
        XCTAssertNotEqual(original.id, callerID)

        // Harn gives the inherited node a child-session identity, while its
        // caller correlation remains the same acknowledged user turn.
        node.id = "session:forked-child:source:inherited-user-event"
        let forked = try XCTUnwrap(service.savedMessages(from: [node]).first)
        XCTAssertEqual(forked.callerMessageId, callerID.uuidString)
        XCTAssertNotEqual(forked.id, original.id)
    }

    func testCanonicalHydrationCannotCollapseDistinctEventsSharingAForeignUUID() throws {
        var first = try XCTUnwrap(loadSessionTimelineGoldenFixture().nodes.first)
        let foreignID = UUID()
        first.links = try JSONDecoder().decode([HarnSessionTimelineLink].self, from: Data(
            "[{\"kind\":\"message\",\"targetId\":\"\(foreignID.uuidString)\"}]".utf8
        ))
        var second = first
        second.id = "session:foreign:source:second-user-event"
        second.name = "A distinct user event"
        second.order += 1
        let service = ChatHistoryService(projectRoot: nil)
        let messages = service.savedMessages(from: [first, second])
        XCTAssertEqual(messages.count, 2, "the canonical projection must be reached")
        XCTAssertEqual(messages.map(\.callerMessageId), [foreignID.uuidString, foreignID.uuidString])
        let tree = ConversationTree()
        for message in messages {
            tree.append(entry: ChatEntry(id: message.id, kind: .userMessage, text: message.text), parentId: nil)
        }
        XCTAssertEqual(tree.nodes.count, 2, "caller correlation must not collapse distinct canonical events")
    }

    func testCanonicalHydrationKeepsCallerLinksSeparateFromRowIdentities() throws {
        var node = try XCTUnwrap(loadSessionTimelineGoldenFixture().nodes.first)
        let service = ChatHistoryService(projectRoot: nil)
        let projectedID = try XCTUnwrap(service.savedMessages(from: [node]).first?.id)
        let callerID = UUID()
        for kind in ["source_event", "tool_call"] {
            node.links = try JSONDecoder().decode([HarnSessionTimelineLink].self, from: Data(
                "[{\"kind\":\"\(kind)\",\"targetId\":\"\(callerID.uuidString)\"}]".utf8
            ))
            XCTAssertEqual(service.savedMessages(from: [node]).first?.id, projectedID)
            XCTAssertNil(service.savedMessages(from: [node]).first?.callerMessageId)
        }
        node.links = try JSONDecoder().decode([HarnSessionTimelineLink].self, from: Data(
            #"[{"kind":"message","targetId":"external-client-opaque-id"}]"#.utf8
        ))
        XCTAssertEqual(service.savedMessages(from: [node]).first?.id, projectedID)
        XCTAssertEqual(service.savedMessages(from: [node]).first?.callerMessageId, "external-client-opaque-id")

        node.links = try JSONDecoder().decode([HarnSessionTimelineLink].self, from: Data(
            "[{\"kind\":\"message\",\"targetId\":\"\(callerID.uuidString)\"}]".utf8
        ))
        XCTAssertEqual(service.savedMessages(from: [node]).first?.id, projectedID)
        XCTAssertEqual(service.savedMessages(from: [node]).first?.callerMessageId, callerID.uuidString)
        node.attributes = .object(["role": .string("assistant")])
        XCTAssertEqual(service.savedMessages(from: [node]).first?.id, projectedID)
        XCTAssertNil(service.savedMessages(from: [node]).first?.callerMessageId)
        node.category = "tool"
        XCTAssertEqual(service.savedMessages(from: [node]).first?.id, projectedID)
    }

    func testSaveAndRestoreEntriesPreservesEntryIdsAndCheckpointAnchors() async throws {
        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-checkpoint-anchor-\(UUID().uuidString)", isDirectory: true)
        tempProjectRoot = projectRoot

        project = .at(projectRoot.path)
        let service = project.chatHistory
        await service.load()
        let conversationId = service.createConversation(title: "Checkpoint anchors")
        defer { service.deleteConversation(id: conversationId) }

        let entryId = UUID()
        var entry = ChatEntry(
            id: entryId,
            kind: .userMessage,
            text: "change the parser"
        )
        entry.historyAnchor = HarnHistoryAnchor(sessionId: "saved-session", sourceEventId: "acknowledged-source")
        entry.callerMessageId = "native-caller-message"

        service.saveEntriesImmediately([entry], for: conversationId)
        let restored = service.restoreEntries(for: conversationId)

        XCTAssertEqual(restored.first?.id, entryId)
        XCTAssertEqual(restored.first?.callerMessageId, "native-caller-message")
        XCTAssertEqual(restored.first?.historyAnchor, entry.historyAnchor)
    }

    /// Harn journals transcript mutations at the runtime boundary. The native
    /// service may update its live projection, but must not recreate the
    /// retired JSON transcript authority.
    func testSaveEntriesImmediatelyDoesNotCreateParallelTranscript() async throws {
        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-immediate-save-\(UUID().uuidString)", isDirectory: true)
        tempProjectRoot = projectRoot

        project = .at(projectRoot.path)
        let service = project.chatHistory
        await service.load()
        let id = service.createConversation(title: "Quit Flush")
        defer { service.deleteConversation(id: id) }

        let entry = ChatEntry(kind: .userMessage, text: "final pre-quit message")
        service.saveEntriesImmediately([entry], for: id, tokenCount: 42)

        let path = projectRoot
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("conversations", isDirectory: true)
            .appendingPathComponent("\(id.uuidString).json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        XCTAssertEqual(service.restoreEntries(for: id).first?.text, "final pre-quit message")
        XCTAssertEqual(service.conversation(id: id)?.tokenCount, 42)
    }

    func testAutoSaveAgentContextCreatesAndAppendsSections() throws {
        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-context-\(UUID().uuidString)", isDirectory: true)
        tempProjectRoot = projectRoot

        let service = ChatHistoryService(projectRoot: nil)
        service.autoSaveAgentContext(
            filesModified: ["Sources/App/main.swift"],
            summary: "Added logging.",
            projectRoot: projectRoot.path
        )
        service.autoSaveAgentContext(
            filesModified: ["Sources/App/utils.swift"],
            summary: "Refined helper behavior.",
            projectRoot: projectRoot.path
        )

        let contextURL = projectRoot
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("agent-context.md")
        let content = try String(contentsOf: contextURL, encoding: .utf8)

        XCTAssertTrue(content.contains("# Agent Context"))
        XCTAssertTrue(content.contains("Sources/App/main.swift"))
        XCTAssertTrue(content.contains("Sources/App/utils.swift"))
        XCTAssertTrue(content.contains("Added logging."))
        XCTAssertTrue(content.contains("Refined helper behavior."))
        XCTAssertEqual(content.components(separatedBy: "## Session").count - 1, 2)
    }

    /// The chat on screen also asks the project's own server for its messages.
    /// That answer would replace the one a test gives, so no server answers.
    private func loadChatsAnsweredOnlyByTheTest(at projectRoot: URL) async -> ChatHistoryService {
        project = .at(projectRoot.path)
        let service = project.chatHistory
        service.sessionServer = { _ in throw LocalAgentServerError.transport("Only the test answers.") }
        // No clean-up either: when it ends it reads the list again, which selects a chat.
        await service.cleanUp?.makeWay()
        await service.load()
        return service
    }

    private func makeCanonicalSessionProjectRoot() throws -> URL {
        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-canonical-chat-\(UUID().uuidString)", isDirectory: true)
        tempProjectRoot = projectRoot
        let harnDirectory = projectRoot.appendingPathComponent(".harn", isDirectory: true)
        try FileManager.default.createDirectory(at: harnDirectory, withIntermediateDirectories: true)
        return HarnCanonicalSessionStore(projectRoot: projectRoot).projectRoot
    }

    private func openCanonicalSessionDatabase(at projectRoot: URL) throws -> OpaquePointer {
        let databaseURL = projectRoot
            .appendingPathComponent(".harn", isDirectory: true)
            .appendingPathComponent("session-store.sqlite")
        var openedDatabase: OpaquePointer?
        XCTAssertEqual(sqlite3_open(databaseURL.path, &openedDatabase), SQLITE_OK)
        return try XCTUnwrap(openedDatabase)
    }

    private func seedCanonicalSessionDatabase(
        _ database: OpaquePointer,
        projectRoot: URL
    ) throws -> Int64 {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try execute(
            database,
            """
            CREATE TABLE sessions (
                id TEXT PRIMARY KEY, title TEXT, cwd TEXT, model TEXT,
                session_type TEXT, project_scope TEXT, parent_session_id TEXT,
                created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL,
                status TEXT NOT NULL, event_count INTEGER NOT NULL,
                last_event_id INTEGER, usage_input INTEGER NOT NULL,
                usage_output INTEGER NOT NULL, usage_cost_usd_micros INTEGER NOT NULL
            );
            CREATE TABLE session_events (
                session_id TEXT NOT NULL, event_id INTEGER NOT NULL,
                parent_event_id INTEGER, actor TEXT, kind TEXT NOT NULL,
                custom_kind TEXT, payload_json TEXT NOT NULL,
                headers_json TEXT NOT NULL, ts_ms INTEGER NOT NULL
            );
            INSERT INTO sessions VALUES (
                'session-native', 'Canonical native chat', '\(projectRoot.path)', 'gpt-5.4',
                'subagent', '\(projectRoot.path)', 'session-parent',
                \(now - 4000), \(now), 'closed', 4, 4, 12, 7, 2500
            );
            INSERT INTO session_events VALUES (
                'session-native', 1, NULL, 'user', 'message', NULL,
                '{"transcript_event":{"kind":"message","role":"user","text":"first"}}',
                '{}', \(now - 3000)
            );
            INSERT INTO session_events VALUES (
                'session-native', 2, 1, 'assistant', 'tool_call', NULL,
                '{"transcript_event":{"kind":"tool_call","metadata":{"tool_call_id":"tool-1","tool_name":"read","input":{"path":"README.md"}}}}',
                '{"tool_call_id":"tool-1"}', \(now - 2000)
            );
            INSERT INTO session_events VALUES (
                'session-native', 3, 2, 'tool', 'tool_result', NULL,
                '{"transcript_event":{"kind":"tool_result","text":"contents","metadata":{"tool_call_id":"tool-1"}}}',
                '{"tool_call_id":"tool-1"}', \(now - 1000)
            );
            INSERT INTO session_events VALUES (
                'session-native', 4, 3, 'harn', 'custom', 'future_event',
                '{"transcript_event":{"kind":"future_event","text":"future detail"}}',
                '{}', \(now)
            );
            """
        )
        return now
    }

    private func loadSessionTimelineGoldenFixture() throws -> HarnSessionTimelineSnapshot {
        let goldenURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../../../../fixtures/session-timeline-golden.json")
            .standardizedFileURL
        return try JSONDecoder().decode(
            HarnSessionTimelineSnapshot.self,
            from: Data(contentsOf: goldenURL)
        )
    }

    private func execute(_ database: OpaquePointer, _ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(database, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? "unknown SQLite error"
            sqlite3_free(error)
            throw NSError(domain: "ChatHistoryTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: message
            ])
        }
    }

    func testCanonicalRestartRehydratesNativeTranscriptWithStableToolLifecycle() throws {
        let manager = ConversationManager()
        let userID = UUID()
        let assistantID = UUID()
        let toolID = UUID()
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let entries = [
            ChatEntry(
                id: userID,
                kind: .userMessage,
                text: "inspect",
                timestamp: startedAt
            ),
            ChatEntry(
                id: assistantID,
                kind: .assistantText,
                text: "done",
                timestamp: startedAt.addingTimeInterval(1)
            ),
            ChatEntry(
                id: toolID,
                kind: .toolCall,
                text: "read",
                timestamp: startedAt,
                toolName: "read",
                toolInputJson: #"{"path":"README.md"}"#,
                toolResult: #"{"text":"hello"}"#
            )
        ]

        manager.restoreCanonicalTranscript(entries, sessionID: "restored-session")
        XCTAssertEqual(manager.representedSessionID, "restored-session")

        XCTAssertEqual(manager.transcriptStore.entries.map(\.id), [
            "user:\(userID.uuidString)",
            "asst:\(assistantID.uuidString)",
            "tool:\(toolID.uuidString)"
        ])
        let tool = try XCTUnwrap(manager.transcriptStore.toolCall(for: toolID.uuidString))
        XCTAssertEqual(tool.lifecycle, .completed)
        XCTAssertEqual(tool.rawInput, .object(["path": .string("README.md")]))
        XCTAssertEqual(tool.rawOutput, .object(["text": .string("hello")]))
        XCTAssertEqual(tool.startedAt, startedAt)
        XCTAssertEqual(tool.endedAt, startedAt)
    }
}
