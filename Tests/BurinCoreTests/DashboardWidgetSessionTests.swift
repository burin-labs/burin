import XCTest
@testable import BurinCore

final class DashboardWidgetSessionTests: XCTestCase {
    func testLifecycleCanEnterSnapshotState() async throws {
        let manifest = makeManifest()
        let session = DashboardWidgetSession(manifest: manifest, bridge: RecordingBridge())

        await session.transition(to: .snapshot)

        let state = await session.state
        XCTAssertEqual(state, .snapshot)
    }

    func testDispatchRejectsUnknownAction() async throws {
        let manifest = makeManifest(actions: [
            DashboardWidgetHostAction(name: "host.echo", summary: "Echo")
        ])
        let session = DashboardWidgetSession(manifest: manifest, bridge: RecordingBridge())

        let request = DashboardWidgetBridgeRequest(id: "1", action: "host.delete_everything")
        let response = await session.dispatch(request)
        XCTAssertEqual(response.ok, false)
        XCTAssertEqual(response.error?.code, "unknown_action")

        let blocked = await session.blockedEvents
        XCTAssertEqual(blocked, [.unknownAction("host.delete_everything")])
    }

    func testDispatchRejectsWhenCapabilityMissing() async throws {
        let manifest = makeManifest(capabilities: [], actions: [
            DashboardWidgetHostAction(name: "host.echo", summary: "Echo")
        ])
        let session = DashboardWidgetSession(manifest: manifest, bridge: RecordingBridge())

        let request = DashboardWidgetBridgeRequest(id: "1", action: "host.echo")
        let response = await session.dispatch(request)
        XCTAssertEqual(response.error?.code, "missing_capability")
    }

    func testDispatchFlowsThroughHostBridge() async throws {
        let manifest = makeManifest(actions: [
            DashboardWidgetHostAction(name: "host.echo", summary: "Echo")
        ])
        let bridge = RecordingBridge(result: .success(.string("pong")))
        let session = DashboardWidgetSession(manifest: manifest, bridge: bridge)

        let request = DashboardWidgetBridgeRequest(
            id: "id-1",
            action: "host.echo",
            payload: .string("ping")
        )
        let response = await session.dispatch(request)
        XCTAssertTrue(response.ok)
        XCTAssertEqual(response.result, .string("pong"))

        let captured = await bridge.captured()
        XCTAssertEqual(captured?.id, "id-1")
        XCTAssertEqual(captured?.action, "host.echo")
        XCTAssertEqual(captured?.payload, .string("ping"))
    }

    func testDecodeRejectsMalformedEnvelope() async throws {
        let manifest = makeManifest()
        let session = DashboardWidgetSession(manifest: manifest, bridge: RecordingBridge())

        let result = await session.decode(envelope: Data("{not json".utf8))
        switch result {
        case .blocked(let blocked):
            guard case .malformedEnvelope = blocked else {
                XCTFail("expected malformedEnvelope, got \(blocked)")
                return
            }
        case .ok:
            XCTFail("expected decode failure")
        }
    }

    func testBridgeRequestEnvelopeRoundTripsKeys() throws {
        let request = DashboardWidgetBridgeRequest(
            id: "1",
            action: "host.echo",
            payload: .object(["foo": .string("bar")])
        )
        let data = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(DashboardWidgetBridgeRequest.self, from: data)
        XCTAssertEqual(decoded, request)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["envelope_version"] as? Int, 1)
    }

    func testBridgeResponseRoundTripsKeys() throws {
        let response = DashboardWidgetBridgeResponse.failure(
            id: "1",
            error: DashboardWidgetBridgeError(code: "x", message: "y")
        )
        let data = try JSONEncoder().encode(response)
        let decoded = try JSONDecoder().decode(DashboardWidgetBridgeResponse.self, from: data)
        XCTAssertEqual(decoded, response)
    }

    private func makeManifest(
        capabilities: [DashboardWidgetCapability] = [.hostBridge],
        actions: [DashboardWidgetHostAction] = []
    ) -> DashboardWidgetManifest {
        DashboardWidgetManifest(
            widgetID: "demo",
            version: "1.0.0",
            title: "Demo",
            summary: "summary",
            fallback: DashboardWidgetFallback(plainText: "fallback"),
            provenance: DashboardProvenance(source: .agent),
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            source: .inlineHTML("<p>hi</p>"),
            capabilities: capabilities,
            hostActions: actions,
            contentHash: "abc"
        )
    }
}

private actor RecordingBridge: DashboardWidgetHostBridge {
    private var lastRequest: DashboardWidgetBridgeRequest?
    private let result: Result<JSONValue?, DashboardWidgetBridgeError>

    init(result: Result<JSONValue?, DashboardWidgetBridgeError> = .success(nil)) {
        self.result = result
    }

    func captured() -> DashboardWidgetBridgeRequest? { lastRequest }

    func handle(
        request: DashboardWidgetBridgeRequest,
        action _: DashboardWidgetHostAction,
        manifest _: DashboardWidgetManifest
    ) async -> Result<JSONValue?, DashboardWidgetBridgeError> {
        lastRequest = request
        return result
    }
}
