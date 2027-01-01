import XCTest
@testable import BurinCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class HarnAgentsSSEParserTests: XCTestCase {
    func testParserHandlesChunkedMultiLineEvents() {
        var parser = StatefulHarnAgentsSSEParser()

        let first = parser.append("id: 41\nevent: message\ndata: {\"type\":\"agent_message")
        XCTAssertTrue(first.isEmpty)

        let second = parser.append("_chunk\",\"content\":\"Hel")
        XCTAssertTrue(second.isEmpty)

        let third = parser.append("lo\"}\ndata: {\"ignored\":true}\n\n")
        XCTAssertEqual(third.count, 1)
        XCTAssertEqual(third[0].id, "41")
        XCTAssertEqual(third[0].event, "message")
        XCTAssertEqual(
            third[0].data,
            "{\"type\":\"agent_message_chunk\",\"content\":\"Hello\"}\n{\"ignored\":true}"
        )
    }

    func testParserIgnoresCommentsAndCarriesLastEventID() {
        var parser = StatefulHarnAgentsSSEParser()
        var events = parser.append("""
        : keepalive
        id: first

        data: {"type":"status","status":{"state":"working"}}

        data: {"type":"status","status":{"state":"completed"}}

        """)
        if let last = parser.finish() { events.append(last) }

        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0].id, "first")
        XCTAssertEqual(events[1].id, "first")
    }
}

final class HarnAgentsEventTranslatorTests: XCTestCase {
    private let translator = HarnAgentsEventTranslator()

    func testTranslatesHarnAgentEventsToNestedACPNotifications() {
        let translated = translator.translate(HarnAgentsSSEEvent(
            id: "evt-1",
            event: "agent_message_chunk",
            data: #"{"type":"agent_message_chunk","session_id":"s1","content":"hello"}"#
        ))

        XCTAssertEqual(translated.lastEventID, "evt-1")
        XCTAssertFalse(translated.isTerminal)
        XCTAssertEqual(translated.notification?.method, "session/update")
        let params = translated.notification?.params?.objectValue
        XCTAssertEqual(params?["sessionId"]?.stringValue, "s1")
        let update = params?["update"]?.objectValue
        XCTAssertEqual(update?["sessionUpdate"]?.stringValue, "agent_message_chunk")
        XCTAssertEqual(update?["content"]?.objectValue?["text"]?.stringValue, "hello")
        XCTAssertEqual(
            update?["content"]?["_meta"]?["harn"]?["visible_delta"]?.stringValue,
            "hello"
        )
    }

    func testTranslatesToolCallAndToolUpdateWithCanonicalStatus() {
        let call = translator.translate(HarnAgentsSSEEvent(data: #"""
        {"type":"tool_call","session_id":"s1","tool_call_id":"t1","tool_name":"read","kind":"read","status":"pending","raw_input":{"path":"README.md"}}
        """#))
        let update = call.notification?.params?.objectValue?["update"]?.objectValue
        XCTAssertEqual(update?["sessionUpdate"]?.stringValue, "tool_call")
        XCTAssertEqual(update?["toolCallId"]?.stringValue, "t1")
        XCTAssertEqual(update?["title"]?.stringValue, "read")
        XCTAssertEqual(update?["status"]?.stringValue, "pending")
        XCTAssertEqual(update?["kind"]?.stringValue, "read")
        XCTAssertEqual(update?["rawInput"]?.objectValue?["path"]?.stringValue, "README.md")

        let completed = translator.translate(HarnAgentsSSEEvent(data: #"""
        {"type":"tool_call_update","session_id":"s1","tool_call_id":"t1","tool_name":"read","status":"succeeded","raw_output":{"ok":true}}
        """#))
        let completedUpdate = completed.notification?.params?.objectValue?["update"]?.objectValue
        XCTAssertEqual(completedUpdate?["sessionUpdate"]?.stringValue, "tool_call_update")
        XCTAssertEqual(completedUpdate?["status"]?.stringValue, "completed")
        XCTAssertEqual(completedUpdate?["rawOutput"]?.objectValue?["ok"]?.boolValue, true)
    }

    /// bc#9389. A deferred call reaches the transcript router only through
    /// this rebuild, so the receipt has to survive it, and the router then
    /// leaves no failed row for the call.
    func testADeferredCallKeepsItsReceiptAndLeavesNoFailedRow() {
        let translated = translator.translate(HarnAgentsSSEEvent(data: #"""
        {"type":"tool_call_update","session_id":"s1","tool_call_id":"t6","tool_name":"edit","status":"failed","dispatch_receipt":{"schema":"harn.agent_tool_batch_disposition.v1","disposition":"deferred"}}
        """#))
        let update = translated.notification?.params?.objectValue?["update"]?.objectValue ?? [:]
        XCTAssertEqual(update["dispatch_receipt"]?["disposition"]?.stringValue, "deferred")

        let store = TranscriptStore()
        let router = TranscriptACPRouter(store: store)
        router.route(updateType: "tool_call", envelope: ["toolCallId": .string("t6"), "name": .string("edit")])
        router.route(updateType: "tool_call_update", envelope: update)
        XCTAssertNil(store.toolCall(for: "t6"))
    }

    func testPassesThroughAlreadyACPShapedNotifications() {
        let translated = translator.translate(HarnAgentsSSEEvent(data: #"""
        {"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"plan","plan":[{"step":"ship","status":"pending"}]}}}
        """#))

        let update = translated.notification?.params?.objectValue?["update"]?.objectValue
        XCTAssertEqual(update?["sessionUpdate"]?.stringValue, "plan")
        XCTAssertEqual(update?["plan"]?.arrayValue?.count, 1)
    }

    func testTranslatesA2AMessageAndTerminalStatus() {
        let message = translator.translate(HarnAgentsSSEEvent(data: #"""
        {"jsonrpc":"2.0","result":{"type":"message","taskId":"task-1","message":{"role":"agent","parts":[{"type":"text","text":"done"}]}}}
        """#))
        let messageUpdate = message.notification?.params?.objectValue?["update"]?.objectValue
        XCTAssertEqual(messageUpdate?["sessionUpdate"]?.stringValue, "agent_message_chunk")
        XCTAssertEqual(messageUpdate?["content"]?.objectValue?["text"]?.stringValue, "done")

        let status = translator.translate(HarnAgentsSSEEvent(id: "42", data: #"""
        {"type":"status","taskId":"task-1","status":{"state":"completed"}}
        """#))
        XCTAssertTrue(status.isTerminal)
        XCTAssertEqual(status.lastEventID, "42")
        let statusUpdate = status.notification?.params?.objectValue?["update"]?.objectValue
        XCTAssertEqual(statusUpdate?["sessionUpdate"]?.stringValue, "log")
        XCTAssertEqual(statusUpdate?["_meta"]?["harn"]?["level"]?.stringValue, "info")
    }

    func testTranslatesCanonicalAgentsEventEnvelopeWithSessionIdentity() {
        let translated = translator.translate(HarnAgentsSSEEvent(
            id: "event_2",
            event: "task.started",
            data: #"{"id":"event_2","object":"event","event":"task.started","session_id":"session-1","task_id":"task-1","payload":{"id":"task-1","object":"task","session_id":"session-1","status":"WORKING"}}"#
        ))

        XCTAssertEqual(translated.lastEventID, "event_2")
        XCTAssertFalse(translated.isTerminal)
        XCTAssertEqual(
            translated.notification?.params?.objectValue?["sessionId"]?.stringValue,
            "session-1"
        )
        XCTAssertEqual(
            translated.notification?.params?.objectValue?["update"]?["sessionUpdate"]?.stringValue,
            "log"
        )
        XCTAssertEqual(
            translated.notification?.params?.objectValue?["update"]?["_meta"]?["harn"]?["eventId"]?.stringValue,
            "event_2"
        )
    }

    func testAvailableCommandsUsesCanonicalSessionUpdateValue() throws {
        let translated = translator.translate(HarnAgentsSSEEvent(data: #"""
        {"type":"available_commands_update","session_id":"s1","commands":[{"name":"retry"}]}
        """#))
        let update = try XCTUnwrap(translated.notification?.params?.objectValue?["update"]?.objectValue)
        XCTAssertEqual(update["sessionUpdate"]?.stringValue, "available_commands_update")
        XCTAssertEqual(update["availableCommands"]?.arrayValue?.count, 1)
        // The translated frame must be one the typed session-update decoder
        // accepts, or the host server refuses it before dispatch.
        guard case .typed(let payload) = HarnSessionUpdatePayload.decode(update) else {
            return XCTFail("the translated available_commands_update was not accepted by the typed decoder")
        }
        XCTAssertEqual(HarnSessionUpdatePayload.kind(of: payload), "available_commands_update")
    }

    func testReplayThenLiveEventsHydrateTranscriptStoreInCursorOrder() throws {
        let store = TranscriptStore()
        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("agents-replay-\(UUID().uuidString)").path
        let delegate = MinimalAgentDelegate()
        let server = HarnHostServer(
            context: AgentContext(projectRoot: projectRoot, task: "test"),
            environment: MinimalAgentEnvironment(projectRoot: projectRoot),
            delegate: delegate,
            pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        )
        server.transcriptStore = store

        var lastEventID = try routeIntoTranscriptStore(
            HarnAgentsSSEEvent(
                id: "evt-1",
                event: "tool_call",
                data: #"""
                {"type":"tool_call","session_id":"s1","tool_call_id":"read-1","tool_name":"read","kind":"read","status":"pending","raw_input":{"path":"README.md"}}
                """#
            ),
            server: server
        )
        XCTAssertEqual(lastEventID, "evt-1")
        XCTAssertEqual(store.toolCall(for: "read-1")?.lifecycle, .pendingExecution)

        lastEventID = try routeIntoTranscriptStore(
            HarnAgentsSSEEvent(
                id: "evt-2",
                event: "tool_call_update",
                data: #"""
                {"type":"tool_call_update","session_id":"s1","tool_call_id":"read-1","tool_name":"read","status":"succeeded","raw_output":{"content":"hello"}}
                """#
            ),
            server: server
        )
        XCTAssertEqual(lastEventID, "evt-2")
        XCTAssertEqual(store.toolCall(for: "read-1")?.lifecycle, .completed)
        XCTAssertEqual(store.toolCall(for: "read-1")?.rawOutput?["content"]?.stringValue, "hello")

        lastEventID = try routeIntoTranscriptStore(
            HarnAgentsSSEEvent(
                id: "evt-3",
                event: "transcript_projected",
                data: #"""
                {"sessionUpdate":"transcript_projected","_meta":{"harn":{"policy":"clean_tool_repair","reason":"replay_projection","prefixHash":"sha256:abcdef123456","keptCount":2,"droppedCount":1}}}
                """#
            ),
            server: server
        )
        XCTAssertEqual(lastEventID, "evt-3")

        guard case .transcriptProjection(let projection)? = store.entries.last else {
            return XCTFail("expected replayed projection marker to hydrate transcript store")
        }
        XCTAssertEqual(projection.policy, "clean_tool_repair")
        XCTAssertEqual(projection.reason, "replay_projection")
        XCTAssertEqual(projection.prefixHash, "sha256:abcdef123456")
        XCTAssertEqual(projection.keptCount, 2)
        XCTAssertEqual(projection.droppedCount, 1)

        lastEventID = try routeIntoTranscriptStore(
            HarnAgentsSSEEvent(
                id: "evt-4",
                event: "tool_call",
                data: #"""
                {"type":"tool_call","session_id":"s1","tool_call_id":"write-1","tool_name":"edit","kind":"edit","status":"pending","raw_input":{"path":"README.md"}}
                """#
            ),
            server: server
        )
        XCTAssertEqual(lastEventID, "evt-4")
        XCTAssertEqual(store.toolCall(for: "write-1")?.lifecycle, .pendingExecution)
        let entries = store.entries
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries.first?.id, "tool:read-1")
        guard case .transcriptProjection = entries[1] else {
            return XCTFail("expected replayed projection to stay between replayed and live tool calls")
        }
        XCTAssertEqual(entries.last?.id, "tool:write-1")
    }

    @discardableResult
    private func routeIntoTranscriptStore(
        _ event: HarnAgentsSSEEvent,
        server: HarnHostServer,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> String? {
        let translated = translator.translate(event)
        let notification = try XCTUnwrap(translated.notification, file: file, line: line)
        server.handleNotification(method: notification.method, params: notification.params)
        return translated.lastEventID
    }
}

final class HarnAgentsSSELineDecoderTests: XCTestCase {
    func testLineDecoderPreservesUTF8SplitAcrossChunks() throws {
        var decoder = HarnAgentsSSELineDecoder()

        XCTAssertEqual(
            try decoder.append(Data("data: {\"content\":\"H".utf8)),
            []
        )
        XCTAssertEqual(try decoder.append(Data([0xC3])), [])
        XCTAssertEqual(try decoder.append(Data([0xA9])), [])
        XCTAssertEqual(
            try decoder.append(Data("\"}\n\n".utf8)),
            ["data: {\"content\":\"Hé\"}", ""]
        )
        XCTAssertNil(try decoder.finish())
    }
}

final class HarnAgentsStreamHostIntegrationTests: XCTestCase {
    func testA2AMessageFlushesThroughExistingHarnHostServerTranscriptPath() async {
        let sessionId = await registerSession()
        let server = makeServer(sessionId: sessionId)
        let translator = HarnAgentsEventTranslator()

        for event in [
            HarnAgentsSSEEvent(data: #"""
            {"type":"message","taskId":"task-1","message":{"role":"agent","parts":[{"type":"text","text":"managed result"}]}}
            """#),
            HarnAgentsSSEEvent(data: #"""
            {"type":"status","taskId":"task-1","status":{"state":"completed"}}
            """#)
        ] {
            let translated = translator.translate(event)
            if let notification = translated.notification {
                server.handleNotification(method: notification.method, params: notification.params)
            }
        }

        let transcript = await transcriptSnapshotAfterAsyncDrain(sessionId: sessionId)
        XCTAssertEqual(transcript.count, 1)
        XCTAssertEqual(transcript[0]["role"], "assistant")
        XCTAssertEqual(transcript[0]["content"], "managed result")
    }

    private func makeServer(sessionId: UUID) -> HarnHostServer {
        let projectRoot = makeProjectRoot()
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let del = MinimalAgentDelegate()
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        let server = HarnHostServer(context: ctx, environment: env, delegate: del, pipelineBridge: bridge)
        server.harnSessionId = sessionId
        return server
    }

    private func registerSession() async -> UUID {
        let entry = HarnSessionEntry(
            kind: .debugLaunch,
            label: "managed",
            projectRoot: makeProjectRoot()
        )
        await HarnSessionRegistryAccess.register(entry)
        addTeardownBlock {
            await HarnSessionRegistryAccess.remove(id: entry.id)
        }
        return entry.id
    }

    private func transcriptSnapshotAfterAsyncDrain(sessionId: UUID) async -> [[String: String]] {
        await Task.yield()
        return await HarnSessionRegistryAccess.entry(id: sessionId)?.transcriptSnapshot ?? []
    }

    private func makeProjectRoot() -> String {
        let projectRoot = NSTemporaryDirectory() + "harn-agents-stream-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: projectRoot) }
        return projectRoot
    }
}
