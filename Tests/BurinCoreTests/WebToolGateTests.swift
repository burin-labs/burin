import XCTest
@testable import BurinCore

/// Tests that the web tools deny gate in HarnHostServer respects webToolsEnabled.
final class WebToolGateTests: XCTestCase {

    private func makeServer(webToolsEnabled: Bool) -> HarnHostServer {
        let projectRoot = NSTemporaryDirectory()
            .appending("web-tool-gate-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(
            atPath: projectRoot,
            withIntermediateDirectories: true
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(atPath: projectRoot)
        }
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        env.webToolsEnabled = webToolsEnabled
        env.toolExecutor = CoreToolExecutor(projectRoot: projectRoot)
        let del = MinimalAgentDelegate()
        let config = AgentPipelineConfig(selectedModelId: "stub", selectedProvider: "stub")
        let ctx = AgentContext(projectRoot: projectRoot, task: "test", config: config)
        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        return HarnHostServer(context: ctx, environment: env, delegate: del, pipelineBridge: bridge)
    }

    /// Canonical ACP v0.12.2 `session/request_permission` request (#2639): the
    /// tool name is on `toolCall.title`, and harn's vendor envelope rides under
    /// `toolCall._meta.harn`.
    private func permissionRequest(toolName: String) -> ACPRequest {
        ACPRequest(id: 1, method: "session/request_permission", params: .object([
            "options": .array([
                .object([
                    "optionId": .string("opaque-allow-once"),
                    "name": .string("Allow once"),
                    "kind": .string("allow_once")
                ]),
                .object([
                    "optionId": .string("opaque-reject"),
                    "name": .string("Reject"),
                    "kind": .string("reject_once")
                ])
            ]),
            "toolCall": .object([
                "title": .string(toolName),
                "rawInput": .object([:]),
                "_meta": .object([
                    "harn": .object(["toolName": .string(toolName)])
                ])
            ])
        ]))
    }

    /// A grant echoes the opaque ID of the offered `allow_once` option.
    private func assertGranted(_ result: ACPValue, _ message: String = "") {
        XCTAssertEqual(result["outcome"]?["outcome"]?.stringValue, "selected", message)
        XCTAssertEqual(result["outcome"]?["optionId"]?.stringValue, "opaque-allow-once", message)
    }

    /// A denial echoes the opaque ID of the offered `reject` option.
    private func assertRejected(_ result: ACPValue, _ message: String = "") {
        XCTAssertEqual(result["outcome"]?["outcome"]?.stringValue, "selected", message)
        XCTAssertEqual(result["outcome"]?["optionId"]?.stringValue, "opaque-reject", message)
    }

    // MARK: - web_search

    func testWebSearchDeniedWhenDisabled() async throws {
        let server = makeServer(webToolsEnabled: false)
        let result = try await server.handleRequest(permissionRequest(toolName: "web_search"))
        assertRejected(result)
        XCTAssertTrue(result["reason"]?.stringValue?.contains("disabled") ?? false)
    }

    func testWebSearchAllowedWhenEnabled() async throws {
        let server = makeServer(webToolsEnabled: true)
        let result = try await server.handleRequest(permissionRequest(toolName: "web_search"))
        assertGranted(result)
    }

    // MARK: - web_fetch

    func testWebFetchDeniedWhenDisabled() async throws {
        let server = makeServer(webToolsEnabled: false)
        let result = try await server.handleRequest(permissionRequest(toolName: "web_fetch"))
        assertRejected(result)
        XCTAssertTrue(result["reason"]?.stringValue?.contains("disabled") ?? false)
    }

    func testWebFetchAllowedWhenEnabled() async throws {
        let server = makeServer(webToolsEnabled: true)
        let result = try await server.handleRequest(permissionRequest(toolName: "web_fetch"))
        assertGranted(result)
    }

    // MARK: - Non-web tools unaffected

    func testReadToolUnaffectedByWebToolsSetting() async throws {
        let server = makeServer(webToolsEnabled: false)
        let result = try await server.handleRequest(permissionRequest(toolName: "read"))
        assertGranted(result)
    }

    func testEditToolUnaffectedByWebToolsSetting() async throws {
        let server = makeServer(webToolsEnabled: false)
        let result = try await server.handleRequest(permissionRequest(toolName: "edit"))
        assertGranted(result)
    }
}
