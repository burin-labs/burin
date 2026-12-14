import XCTest
@testable import BurinCore

final class AgentEnvironmentReminderTests: XCTestCase {
    func testHookWarningsUseEphemeralCacheRoleHint() async throws {
        let environment = WarningHookEnvironment(projectRoot: "/tmp/burin-warning-hook")

        let result = await environment.executeHook(
            event: .postToolUse,
            context: ["tool_name": "edit", "path": "Sources/App.swift"]
        )

        guard case let .reminders(reminders) = result else {
            return XCTFail("expected warning reminder")
        }
        XCTAssertEqual(reminders.map(\.body), ["first warning\nsecond warning"])
        XCTAssertEqual(reminders.first?.roleHint, .ephemeralCache)
    }
}

private final class WarningHookEnvironment: AgentEnvironment {
    let provider: LLMProviderInfo? = nil
    let projectRoot: String
    let hasProjectOpen = true
    let webToolsEnabled = false
    let scanResult: ScanResult? = nil
    var toolExecutor: CoreToolExecutor? { nil }
    var agentMode: AgentMode { .agent }
    var lspManager: (any LSPRPCManaging)? { nil }
    var messageHistory: [[String: Any]] { [] }

    init(projectRoot: String) {
        self.projectRoot = projectRoot
    }

    func executeHook(_ request: HookExecutionRequest) async -> HookExecutionResponse {
        HookExecutionResponse(warnings: ["first warning", "second warning"])
    }

    func userReminderRulesSnapshot() async -> ReminderRulesSnapshot { .empty }
    func validateFiles(_ paths: [String]) async -> [String] { [] }
    func formatFiles(_ paths: [String]) async {}
    func notifyFilesChanged(_ paths: [String]) {}
    func appendMessage(_ message: [String: Any]) {}
    func replaceMessage(at index: Int, with message: [String: Any]) {}
    func compressHistoryIfNeeded() {}
    func agentRunDidStart() {}
    func agentRunDidStep() {}
    func agentRunDidFinish() {}
}
