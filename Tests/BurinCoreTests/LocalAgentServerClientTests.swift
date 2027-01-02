import XCTest
@testable import BurinCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class LocalAgentServerClientTests: XCTestCase {
    func testNon2xxResponseSurfacesAsRequestFailed() async {
        let stub = StubLocalAgentHTTPClient(
            routes: ["/v1/sessions": #"{"error":"unauthorized"}"#],
            statusCode: 401
        )
        do {
            let client = try LocalAgentServerClient(
                baseURL: XCTUnwrap(URL(string: "http://127.0.0.1:8787/")),
                apiKey: "wrong",
                httpClient: stub
            )
            try await client.openStore()
            XCTFail("expected the refused request to throw")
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
            baseURL: XCTUnwrap(URL(string: "http://127.0.0.1:8787/")),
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
            baseURL: XCTUnwrap(URL(string: "http://127.0.0.1:8787/")),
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
