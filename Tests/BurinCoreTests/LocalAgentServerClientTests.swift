import XCTest
@testable import BurinCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class LocalAgentServerClientTests: XCTestCase {
    func testSnapshotParsesEachEndpoint() async throws {
        let stub = StubLocalAgentHTTPClient(routes: [
            "/health": #"{"ok":true,"status":"ok","version":"0.8.16"}"#,
            "/v1": #"""
            {"protocol_version":"agents-protocol-2026-04-25","resources":{"sessions":"/v1/sessions","events":"/v1/events"}}
            """#,
            "/v1/sessions": #"""
            {"data":[
              {"id":"sess-1","workspace_id":"ws-1","status":"running","metadata":{"source":"burin-attach"}}
            ],"has_more":false}
            """#,
            "/v1/events": #"""
            {"data":[
              {"id":"evt-1","type":"agent_message_chunk","session_id":"sess-1","task_id":"task-1","created_at":"2026-05-14T00:00:00Z"}
            ]}
            """#,
            "/v1/permission-requests": #"""
            {"data":[
              {"id":"perm-1","session_id":"sess-1","tool_name":"write","summary":"Write README.md","status":"pending"}
            ]}
            """#
        ])
        let client = try LocalAgentServerClient(
            baseURLString: "http://127.0.0.1:8787",
            apiKey: "secret",
            httpClient: stub
        )

        let snapshot = try await client.snapshot()

        XCTAssertEqual(snapshot.health.ok, true)
        XCTAssertEqual(snapshot.health.version, "0.8.16")
        XCTAssertEqual(snapshot.discovery.protocolVersion, "agents-protocol-2026-04-25")
        XCTAssertEqual(snapshot.discovery.resources["sessions"], "/v1/sessions")
        XCTAssertEqual(snapshot.sessions.count, 1)
        XCTAssertEqual(snapshot.sessions.first?.id, "sess-1")
        XCTAssertEqual(snapshot.sessions.first?.workspaceID, "ws-1")
        XCTAssertEqual(snapshot.events.count, 1)
        XCTAssertEqual(snapshot.events.first?.type, "agent_message_chunk")
        XCTAssertEqual(snapshot.events.first?.sessionID, "sess-1")
        XCTAssertEqual(snapshot.permissionRequests.count, 1)
        XCTAssertEqual(snapshot.permissionRequests.first?.toolName, "write")
        XCTAssertEqual(snapshot.permissionRequests.first?.summary, "Write README.md")

        for request in stub.requests {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Harn-Agents-Protocol-Version"),
                HarnAgentsProtocol.version
            )
        }
        let paths = stub.requests.compactMap { $0.url?.path }
        XCTAssertEqual(paths.sorted(), [
            "/health",
            "/v1",
            "/v1/events",
            "/v1/permission-requests",
            "/v1/sessions"
        ])
    }

    func testSnapshotOmitsAuthHeaderWhenNoTokenConfigured() async throws {
        let stub = StubLocalAgentHTTPClient(routes: [
            "/health": #"{"ok":true}"#,
            "/v1": #"{"protocol_version":"agents-protocol-2026-04-25"}"#,
            "/v1/sessions": #"{"data":[]}"#,
            "/v1/events": #"{"data":[]}"#,
            "/v1/permission-requests": #"{"data":[]}"#
        ])
        let client = try LocalAgentServerClient(
            baseURLString: "http://127.0.0.1:8787",
            httpClient: stub
        )

        _ = try await client.snapshot()

        for request in stub.requests {
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        }
    }

    func testRespondToPermissionRequestSendsCanonicalBody() async throws {
        let stub = StubLocalAgentHTTPClient(routes: [
            "/v1/permission-requests/perm-1/respond": #"{"ok":true}"#
        ])
        let client = try LocalAgentServerClient(
            baseURLString: "http://127.0.0.1:8787",
            apiKey: "secret",
            httpClient: stub
        )

        try await client.respondToPermissionRequest(
            requestID: "perm-1",
            approved: true,
            notes: "looks good"
        )

        XCTAssertEqual(stub.requests.first?.httpMethod, "POST")
        XCTAssertEqual(
            stub.requests.first?.url?.path,
            "/v1/permission-requests/perm-1/respond"
        )
        let body = try XCTUnwrap(stub.jsonBody(at: 0))
        XCTAssertEqual(body["approved"] as? Bool, true)
        XCTAssertEqual(body["outcome"] as? String, "approved")
        XCTAssertEqual(body["reviewer"] as? String, "burin-app")
        XCTAssertEqual(body["notes"] as? String, "looks good")
        let metadata = try XCTUnwrap(body["metadata"] as? [String: Any])
        XCTAssertEqual(metadata["source"] as? String, "burin-app")
    }

    func testFetchSessionRaisesWhenIDMissing() async {
        let stub = StubLocalAgentHTTPClient(routes: [
            "/v1/sessions/sess-1": #"{"object":"session"}"#
        ])
        do {
            let client = try LocalAgentServerClient(
                baseURLString: "http://127.0.0.1:8787",
                httpClient: stub
            )
            _ = try await client.fetchSession(sessionID: "sess-1")
            XCTFail("expected fetchSession to throw")
        } catch let error as LocalAgentServerError {
            XCTAssertEqual(error, LocalAgentServerError.missingField("id"))
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testNon2xxResponseSurfacesAsRequestFailed() async {
        let stub = StubLocalAgentHTTPClient(
            routes: ["/health": #"{"error":"unauthorized"}"#],
            statusCode: 401
        )
        do {
            let client = try LocalAgentServerClient(
                baseURLString: "http://127.0.0.1:8787",
                apiKey: "wrong",
                httpClient: stub
            )
            _ = try await client.fetchHealth()
            XCTFail("expected fetchHealth to throw")
        } catch let error as LocalAgentServerError {
            guard case LocalAgentServerError.requestFailed(let statusCode, _) = error else {
                XCTFail("expected requestFailed, got \(error)")
                return
            }
            XCTAssertEqual(statusCode, 401)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testTaskStreamConfigurationDerivesFromBaseURLAndToken() throws {
        let client = try LocalAgentServerClient(
            baseURLString: "http://127.0.0.1:8787/",
            apiKey: "secret",
            httpClient: StubLocalAgentHTTPClient(routes: [:])
        )

        let configuration = client.taskStreamConfiguration(taskID: "task-1")

        XCTAssertEqual(configuration.streamURL.absoluteString, "http://127.0.0.1:8787/v1/tasks/task-1/stream")
        XCTAssertEqual(configuration.bearerToken, "secret")
    }

    func testSessionEventStreamConfigurationKeepsAttachStreamOpenAcrossTaskTerminalEvents() throws {
        let client = try LocalAgentServerClient(
            baseURLString: "http://127.0.0.1:8787/",
            apiKey: "secret",
            httpClient: StubLocalAgentHTTPClient(routes: [:])
        )

        let configuration = client.sessionEventStreamConfiguration(
            sessionID: "sess-1",
            afterEventID: "event_0001"
        )

        XCTAssertEqual(
            configuration.streamURL.absoluteString,
            "http://127.0.0.1:8787/v1/sessions/sess-1/events/stream"
        )
        XCTAssertEqual(configuration.bearerToken, "secret")
        XCTAssertEqual(configuration.initialLastEventID, "event_0001")
        XCTAssertFalse(configuration.closesOnTerminalEvent)
    }

    func testSessionTasksAndEventsUseSessionScopedEndpoints() async throws {
        let stub = StubLocalAgentHTTPClient(routes: [
            "/v1/sessions/sess-1/events": #"""
            {"data":[{"id":"event_1","event":"session.update","session_id":"sess-1","payload":{"ok":true}}]}
            """#,
            "/v1/sessions/sess-1/tasks": #"""
            {"data":[{"id":"task-1","session_id":"sess-1","status":"WORKING","input":{"text":"ship it"}}]}
            """#
        ])
        let client = try LocalAgentServerClient(
            baseURLString: "http://127.0.0.1:8787/",
            httpClient: stub
        )

        let events = try await client.listSessionEvents(sessionID: "sess-1")
        let tasks = try await client.listSessionTasks(sessionID: "sess-1")

        XCTAssertEqual(events.map(\.id), ["event_1"])
        XCTAssertEqual(events.first?.type, "session.update")
        XCTAssertEqual(tasks.map(\.id), ["task-1"])
        XCTAssertEqual(tasks.first?.status, "WORKING")
        XCTAssertFalse(try XCTUnwrap(tasks.first).isTerminal)
        XCTAssertEqual(stub.requests.map { $0.url?.path }, [
            "/v1/sessions/sess-1/events",
            "/v1/sessions/sess-1/tasks"
        ])
    }

    func testSubmitSessionTaskSendsPromptAndProjectMetadata() async throws {
        let stub = StubLocalAgentHTTPClient(routes: [
            "/v1/sessions/sess-1/tasks": #"""
            {"id":"task-1","session_id":"sess-1","status":"WORKING","input":{"text":"ship it"}}
            """#
        ])
        let client = try LocalAgentServerClient(
            baseURLString: "http://127.0.0.1:8787/",
            apiKey: "secret",
            httpClient: stub
        )

        let task = try await client.submitSessionTask(
            sessionID: "sess-1",
            prompt: "ship it",
            projectRoot: "/repo"
        )

        XCTAssertEqual(task.id, "task-1")
        XCTAssertEqual(stub.requests.first?.httpMethod, "POST")
        XCTAssertEqual(stub.requests.first?.url?.path, "/v1/sessions/sess-1/tasks")
        let body = try XCTUnwrap(stub.jsonBody(at: 0))
        let input = try XCTUnwrap(body["input"] as? [String: Any])
        XCTAssertEqual(input["role"] as? String, "user")
        let parts = try XCTUnwrap(input["parts"] as? [[String: Any]])
        XCTAssertEqual(parts.first?["type"] as? String, "text")
        XCTAssertEqual(parts.first?["text"] as? String, "ship it")
        XCTAssertEqual(parts.first?["visibility"] as? String, "public")
        let metadata = try XCTUnwrap(body["metadata"] as? [String: Any])
        XCTAssertEqual(metadata["source"] as? String, "burin-app")
        XCTAssertEqual(metadata["launch_kind"] as? String, "local_agent_attach")
        XCTAssertEqual(metadata["project_root"] as? String, "/repo")
    }

    func testCancelTaskUsesCanonicalCancelEndpoint() async throws {
        let stub = StubLocalAgentHTTPClient(routes: [
            "/v1/tasks/task-1/cancel": #"{"id":"task-1","status":"CANCELED"}"#
        ])
        let client = try LocalAgentServerClient(
            baseURLString: "http://127.0.0.1:8787/",
            httpClient: stub
        )

        try await client.cancelTask(taskID: "task-1", reason: "stop")

        XCTAssertEqual(stub.requests.first?.httpMethod, "POST")
        XCTAssertEqual(stub.requests.first?.url?.path, "/v1/tasks/task-1/cancel")
        let body = try XCTUnwrap(stub.jsonBody(at: 0))
        XCTAssertEqual(body["reason"] as? String, "stop")
        XCTAssertEqual(body["source"] as? String, "burin-app")
    }

    func testLiveClientAttachUsesHarnOwnedRoleDefaults() async throws {
        let stub = StubLocalAgentHTTPClient(routes: [
            "/v1/sessions/sess-1/attach": #"""
            {
              "client": {
                "client_id": "mobile-1",
                "mode": "observer",
                "attached_at": "2026-08-12T20:00:00Z",
                "last_seen_at": "2026-08-12T20:00:00Z",
                "prompt_injection": false,
                "permission_routing": false,
                "metadata": {"surface":"mobile-web"}
              },
              "previous_controller_id": "desktop-1",
              "active_controller_id": "desktop-1",
              "clients": []
            }
            """#
        ])
        let client = try LocalAgentServerClient(
            baseURLString: "http://127.0.0.1:8787/",
            apiKey: "secret",
            httpClient: stub
        )

        let state = try await client.attachLiveClient(
            sessionID: "sess-1",
            clientID: "mobile-1",
            mode: .observer,
            metadata: ["surface": .string("mobile-web")]
        )

        XCTAssertEqual(state.client?.clientID, "mobile-1")
        XCTAssertEqual(state.client?.mode, .observer)
        XCTAssertEqual(state.client?.promptInjection, false)
        XCTAssertEqual(state.client?.permissionRouting, false)
        XCTAssertEqual(state.activeControllerID, "desktop-1")
        let body = try XCTUnwrap(stub.jsonBody(at: 0))
        XCTAssertEqual(body["client_id"] as? String, "mobile-1")
        XCTAssertEqual(body["mode"] as? String, "observer")
        XCTAssertEqual(body["takeover"] as? Bool, false)
        XCTAssertNil(body["prompt_injection"])
        XCTAssertNil(body["permission_routing"])
        XCTAssertEqual((body["metadata"] as? [String: Any])?["surface"] as? String, "mobile-web")
    }

    func testListsLiveClientsAndSendsCanonicalSteeringMessage() async throws {
        let stub = StubLocalAgentHTTPClient(routes: [
            "/v1/sessions/sess-1/live-clients": #"""
            {"object":"list","data":[{
              "client_id":"desktop-1",
              "mode":"controller",
              "attached_at":"2026-08-12T20:00:00Z",
              "last_seen_at":"2026-08-12T20:00:01Z",
              "prompt_injection":true,
              "permission_routing":true,
              "metadata":{"surface":"desktop"}
            }]}
            """#,
            "/v1/tasks/task-1/messages": #"""
            {"id":"message-1","object":"message","role":"user","parts":[]}
            """#
        ])
        let client = try LocalAgentServerClient(
            baseURLString: "http://127.0.0.1:8787/",
            apiKey: "secret",
            httpClient: stub
        )

        let peers = try await client.listLiveClients(sessionID: "sess-1")
        let messageID = try await client.sendTaskMessage(
            taskID: "task-1",
            kind: .input,
            text: "Steer toward the failing test.",
            metadata: ["source": .string("mobile-web")]
        )

        XCTAssertEqual(peers.map(\.clientID), ["desktop-1"])
        XCTAssertEqual(peers.first?.mode, .controller)
        XCTAssertEqual(messageID, "message-1")
        XCTAssertEqual(stub.requests.last?.url?.path, "/v1/tasks/task-1/messages")
        let body = try XCTUnwrap(stub.jsonBody(at: 1))
        XCTAssertEqual(body["kind"] as? String, "input")
        let message = try XCTUnwrap(body["message"] as? [String: Any])
        XCTAssertEqual(message["role"] as? String, "user")
        XCTAssertEqual((message["metadata"] as? [String: Any])?["source"] as? String, "mobile-web")
        let parts = try XCTUnwrap(message["parts"] as? [[String: Any]])
        XCTAssertEqual(parts.first?["text"] as? String, "Steer toward the failing test.")
        XCTAssertEqual(parts.first?["visibility"] as? String, "public")
    }

    func testForkCanonicalSessionSendsExactLineageBoundary() async throws {
        let stub = StubLocalAgentHTTPClient(routes: [
            "/v1/session-store/sessions/parent/boundaries": #"""
            {"tip":{"schema":"harn.canonical_session_boundary.v1","session_id":"parent","event_id":91,"record_hash":"tip-record"},"positions":[{"source_event_id":"selected-source","origin_session_id":"parent","before_boundary":{"schema":"harn.canonical_session_boundary.v1","session_id":"parent","event_id":7,"record_hash":"before-record"},"boundary":{"schema":"harn.canonical_session_boundary.v1","session_id":"parent","event_id":42,"record_hash":"selected-record"}}]}
            """#,
            "/v1/session-store/sessions/parent/fork": #"{"id":"child"}"#
        ])
        let client = try LocalAgentServerClient(
            baseURLString: "http://127.0.0.1:8787/",
            httpClient: stub
        )

        try await client.forkCanonicalSession(
            request: .init(sourceSessionId: "parent", selection: .afterSourceEvent("selected-source")),
            childSessionID: "child"
        )

        XCTAssertEqual(stub.requests.map(\.httpMethod), ["GET", "POST"])
        XCTAssertEqual(
            stub.requests.last?.url?.path,
            "/v1/session-store/sessions/parent/fork"
        )
        let body = try XCTUnwrap(stub.jsonBody(at: 1))
        XCTAssertNil(body["at_event_id"])
        let boundary = try XCTUnwrap(body["canonical_boundary"] as? [String: Any])
        XCTAssertEqual(boundary["session_id"] as? String, "parent")
        XCTAssertEqual(boundary["event_id"] as? Int, 42)
        XCTAssertEqual(boundary["record_hash"] as? String, "selected-record")
        XCTAssertEqual(body["child_session_id"] as? String, "child")

        do {
            try await client.forkCanonicalSession(
                request: .init(sourceSessionId: "parent", selection: .afterSourceEvent("unacknowledged")),
                childSessionID: "must-not-exist"
            )
            XCTFail("an unacknowledged selection must refuse before POST")
        } catch HarnSessionForkError.unacknowledgedSelection {}
        XCTAssertEqual(stub.requests.map(\.httpMethod), ["GET", "POST", "GET"])
    }

    func testFetchCanonicalTimelineDecodesHarnSemanticNodes() async throws {
        let stub = StubLocalAgentHTTPClient(routes: [
            "/v1/session-store/sessions/sess-1/timeline": #"""
            {
              "schemaVersion": 1,
              "query": {
                "sessionId": "sess-1",
                "fromCursor": {"topics": {}}
              },
              "cursor": {"topics": {"session:sess-1": 1}},
              "coverage": {"returned": 1, "available": 1, "truncated": false},
              "nodes": [{
                "id": "session:sess-1:event:1",
                "children": [],
                "category": "message",
                "kind": "message",
                "name": "hello",
                "status": "completed",
                "occurredAtMs": 42,
                "attributes": {"role": "assistant"},
                "references": [],
                "links": [],
                "order": 0
              }]
            }
            """#
        ])
        let client = try LocalAgentServerClient(
            baseURLString: "http://127.0.0.1:8787/",
            httpClient: stub
        )

        let timeline = try await client.fetchCanonicalSessionTimeline(sessionID: "sess-1")

        XCTAssertEqual(timeline.schemaVersion, 1)
        XCTAssertEqual(timeline.nodes.first?.id, "session:sess-1:event:1")
        XCTAssertEqual(
            timeline.nodes.first?.attributes.objectValue?["role"]?.stringValue,
            "assistant"
        )
        XCTAssertEqual(
            stub.requests.first?.url?.path,
            "/v1/session-store/sessions/sess-1/timeline"
        )
        XCTAssertEqual(
            URLComponents(
                url: try XCTUnwrap(stub.requests.first?.url),
                resolvingAgainstBaseURL: false
            )?.queryItems?.first?.value,
            "100000"
        )
    }

    func testAppendCanonicalSessionEventUsesHarnCustomEventEnvelope() async throws {
        let stub = StubLocalAgentHTTPClient(routes: [
            "/v1/session-store/sessions/sess-1/events": #"{"event_id":7}"#
        ])
        let client = try LocalAgentServerClient(
            baseURLString: "http://127.0.0.1:8787/",
            httpClient: stub
        )

        let eventID = try await client.appendCanonicalSessionEvent(
            sessionID: "sess-1",
            customType: "burin.feedback.v1",
            payload: ["kind": .string("good"), "node_id": .string("node-1")]
        )

        XCTAssertEqual(eventID, 7)
        XCTAssertEqual(stub.requests.first?.httpMethod, "POST")
        let body = try XCTUnwrap(stub.jsonBody(at: 0))
        XCTAssertEqual((body["kind"] as? [String: Any])?["kind"] as? String, "custom")
        XCTAssertEqual(
            (body["kind"] as? [String: Any])?["type"] as? String,
            "burin.feedback.v1"
        )
        XCTAssertEqual((body["payload"] as? [String: Any])?["node_id"] as? String, "node-1")
    }

    func testGeneratedSwiftContractDecodesCrossSurfaceGoldenSequence() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(
            contentsOf: repositoryRoot
                .appendingPathComponent("fixtures/session-timeline-golden.json")
        )

        let snapshot = try JSONDecoder().decode(HarnSessionTimelineSnapshot.self, from: data)

        XCTAssertEqual(
            snapshot.nodes.map { [$0.id, $0.kind, $0.status, String($0.order)] },
            [
                [
                    "session:session-golden:run:run-1:turn:turn-1:message:user",
                    "message", "completed", "0"
                ],
                [
                    "session:session-golden:run:run-1:turn:turn-1:message:assistant",
                    "message", "completed", "1"
                ],
                [
                    "session:session-golden:run:run-1:turn:turn-1:tool:tool-1",
                    "tool_result", "completed", "2"
                ],
                [
                    "session:session-golden:run:run-1:turn:turn-1:terminal",
                    "terminal", "completed", "3"
                ]
            ]
        )
    }
}

final class LocalAgentSessionLocatorTests: XCTestCase {
    func testParsesBurinSessionURL() throws {
        let url = try XCTUnwrap(URL(string: "burin://session/sess-1?server=http://127.0.0.1:8787&token=secret"))

        let locator = try XCTUnwrap(LocalAgentSessionLocator(url: url))

        XCTAssertEqual(locator.sessionID, "sess-1")
        XCTAssertEqual(locator.serverURL?.absoluteString, "http://127.0.0.1:8787")
        XCTAssertEqual(locator.apiKey, "secret")
    }

    func testParsesBurinAttachSessionAlias() throws {
        let url = try XCTUnwrap(URL(string: "burin://attach/session/sess-2?server=http://127.0.0.1:9999"))

        let locator = try XCTUnwrap(LocalAgentSessionLocator(url: url))

        XCTAssertEqual(locator.sessionID, "sess-2")
        XCTAssertEqual(locator.serverURL?.absoluteString, "http://127.0.0.1:9999")
        XCTAssertNil(locator.apiKey)
    }

    func testRejectsOAuthAndOpenURLs() throws {
        let oauth = try XCTUnwrap(URL(string: "burin://mcp/oauth?code=abc"))
        let openProject = try XCTUnwrap(URL(string: "burin://open?path=/repo"))

        XCTAssertNil(LocalAgentSessionLocator(url: oauth))
        XCTAssertNil(LocalAgentSessionLocator(url: openProject))
    }
}

private final class StubLocalAgentHTTPClient: HarnAgentsHTTPClient, @unchecked Sendable {
    private let storage = StubStorage()
    private let routes: [String: Data]
    private let statusCode: Int

    init(routes: [String: String], statusCode: Int = 200) {
        self.routes = routes.mapValues { Data($0.utf8) }
        self.statusCode = statusCode
    }

    var requests: [URLRequest] { storage.snapshot() }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        storage.append(request)
        let path = request.url?.path ?? ""
        let body = routes[path] ?? Data("{}".utf8)
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "http://localhost.invalid")!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        return (body, response)
    }

    func jsonBody(at index: Int) throws -> [String: Any]? {
        let snapshot = requests
        guard index < snapshot.count, let body = snapshot[index].httpBody else { return nil }
        return try JSONSerialization.jsonObject(with: body) as? [String: Any]
    }
}

private final class StubStorage: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [URLRequest] = []

    func append(_ request: URLRequest) {
        lock.lock()
        defer { lock.unlock() }
        seen.append(request)
    }

    func snapshot() -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }
}
