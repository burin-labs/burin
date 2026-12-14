import XCTest
@testable import BurinCore

final class HarnHostServerEmitPlanStatusTests: XCTestCase {
    func testEmitPlanCapabilityAcceptsDirectStatusPayload() async throws {
        let projectRoot = makeProjectRoot()
        let delegate = RecordingStatusEmitPlanDelegate(accepted: true)
        let context = AgentContext(projectRoot: projectRoot, task: "test")
        context.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        let server = HarnHostServer(
            context: context,
            environment: MinimalAgentEnvironment(projectRoot: projectRoot),
            delegate: delegate,
            pipelineBridge: bridge
        )

        _ = try await server.dispatchHostCall(
            capability: "agent",
            operation: "emit_plan",
            params: ["id": "s1", "status": "completed"]
        )

        XCTAssertEqual(delegate.lastPlan?["id"] as? String, "s1")
        XCTAssertEqual(delegate.lastPlan?["status"] as? String, "completed")
        XCTAssertTrue(delegate.lastRawText?.contains(#""id":"s1""#) ?? false)
    }

    private func makeProjectRoot() -> String {
        let projectRoot = NSTemporaryDirectory() + "harn-emit-plan-status-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: projectRoot) }
        return projectRoot
    }
}

private final class RecordingStatusEmitPlanDelegate: AgentDelegate {
    private struct State {
        var lastPlan: [String: Any]?
        var lastRawText: String?
    }
    private let accepted: Bool
    private let state = MutexBox(initialState: State())

    var lastPlan: [String: Any]? { state.withLock { $0.lastPlan } }
    var lastRawText: String? { state.withLock { $0.lastRawText } }

    init(accepted: Bool) {
        self.accepted = accepted
    }

    func agentDidEmitPlan(plan: [String: Any], rawText: String) async -> Bool {
        state.withLock {
            $0.lastPlan = plan
            $0.lastRawText = rawText
        }
        return accepted
    }
}
