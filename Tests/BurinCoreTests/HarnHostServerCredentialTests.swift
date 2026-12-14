import XCTest
@testable import BurinCore

final class HarnHostServerCredentialTests: XCTestCase {
    private func projectRoot() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-credential-test-\(UUID().uuidString)", isDirectory: true)
            .path
    }

    private func makeServer(environment: MinimalAgentEnvironment) -> HarnHostServer {
        let delegate = MinimalAgentDelegate()
        let context = AgentContext(projectRoot: environment.projectRoot, task: "test")
        context.hostCallbacks = HostCallbackRegistry()
        return HarnHostServer(
            context: context,
            environment: environment,
            delegate: delegate,
            pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        )
    }

    func testCredentialsUseDeclaredDotenvBeforeDurableStore() async throws {
        let environment = MinimalAgentEnvironment(projectRoot: projectRoot())
        environment.credentialEnvironment = ["BURIN_TEST_CONNECTED_SERVICE_TOKEN": "dotenv-token"]
        let server = makeServer(environment: environment)

        let result = try await server.dispatchHostCall(
            capability: "credentials",
            operation: "get",
            params: [
                "account": "missing/test-account",
                "environment_names": ["BURIN_TEST_CONNECTED_SERVICE_TOKEN"]
            ]
        )

        let object = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(object["value"] as? String, "dotenv-token")
        XCTAssertEqual(object["source"] as? String, "dotenv:BURIN_TEST_CONNECTED_SERVICE_TOKEN")
    }

    func testCredentialsRejectInvalidEnvironmentName() async throws {
        let environment = MinimalAgentEnvironment(projectRoot: projectRoot())
        let server = makeServer(environment: environment)

        let result = try await server.dispatchHostCall(
            capability: "credentials",
            operation: "get",
            params: [
                "account": "missing/test-account",
                "environment_names": ["lowercase"]
            ]
        )

        let object = try XCTUnwrap(result as? [String: Any])
        XCTAssertTrue((object["error"] as? String)?.contains("uppercase") == true)
    }
}
