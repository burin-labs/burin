@testable import BurinCore
import XCTest

final class HarnHostServerCacheInvalidationTests: XCTestCase {
    private func call(_ params: [String: ACPValue]) async throws -> ACPValue {
        let environment = MinimalAgentEnvironment(projectRoot: NSTemporaryDirectory())
        let delegate = CacheInvalidationDelegate()
        let config = AgentPipelineConfig(selectedModelId: "stub-model", selectedProvider: "stub")
        let context = AgentContext(
            projectRoot: environment.projectRoot,
            task: "cache-invalidation-test",
            config: config
        )
        let bridge = HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        let server = HarnHostServer(
            context: context,
            environment: environment,
            delegate: delegate,
            pipelineBridge: bridge
        )
        let request = ACPRequest(id: 1, method: "builtin_call", params: .object([
            "name": .string("host_call"),
            "args": .array([.string("workspace.invalidate_caches"), .object(params)])
        ]))
        return try await server.handleRequest(request)
    }

    func testInvalidateCachesReturnsSuccess() async throws {
        let result = try await call(["path": .string("Package.swift")])
        XCTAssertEqual(result["success"]?.boolValue, true)
    }

    func testInvalidateCachesRejectsMissingOrBlankPath() async throws {
        for params: [String: ACPValue] in [[:], ["path": .string("")], ["path": .string("  \n")]] {
            let result = try await call(params)
            XCTAssertEqual(result["success"]?.boolValue, false)
            XCTAssertEqual(result["is_error"]?.boolValue, true)
            XCTAssertEqual(result["message"]?.stringValue, "missing path")
        }
    }
}

private final class CacheInvalidationDelegate: AgentDelegate {
    func agentDidReceiveWarning(_ message: String) {}
    func agentDidUpdateProgress(_ progress: AgentProgress) {}
    func agentDidComplete(summary: String?) {}
    func agentDidFail(error: String) {}
}
