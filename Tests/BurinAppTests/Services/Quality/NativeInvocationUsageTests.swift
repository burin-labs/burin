import Foundation
import XCTest
import BurinCore
import AcceptanceSupport
import ViewInspector
@testable import BurinApp

@MainActor
final class NativeInvocationUsageTests: XCTestCase {
    func testResumedPreStartFailureCannotReplayThePreviousInvocationsUsage() async throws {
        let context = try makeContext()
        defer { context.close() }
        let tracker = context.tracker
        let manager = context.manager
        let loader = context.loader
        let root = context.root

        let first = try await attempt("first", start: .new, context: context)
        let firstUsage = try XCTUnwrap(first.settlement.measurement)
        XCTAssertEqual(firstUsage.usage.inputTokens, 3)
        XCTAssertEqual(firstUsage.usage.callCount, 1)
        XCTAssertEqual(tracker.sessionInputTokens, 3)
        XCTAssertNotNil(tracker.agentRunUsage)
        XCTAssertEqual(try providerRequestCount(root), 1)
        let firstCost = tracker.sessionCostUSD
        XCTAssertGreaterThan(firstCost, 0, "the local provider response must carry canonically priced usage")
        let firstRequests = tracker.allTimeRequestCount

        let refused = try await attempt("fail-before-start", start: .resume(first.sessionID), context: context)
        XCTAssertTrue(try XCTUnwrap(refused.failure).contains("INVOCATION_USAGE_PRE_START_FAILURE"),
                      "the resumed prompt must reach the deliberate pre-agent failure")
        let staleProjection = try await loader.runViewFromSessionAsync(sessionID: first.sessionID, projectRoot: root.path)
        XCTAssertEqual(staleProjection.evidence.executionId, firstUsage.executionID)
        XCTAssertEqual(staleProjection.usage.inputTokens, 3, "the real session projection still holds prior usage")
        XCTAssertNil(refused.settlement.measurement)
        XCTAssertEqual(try providerRequestCount(root), 1, "the refused attempt must not reach provider transport")
        XCTAssertEqual(tracker.sessionInputTokens, 3)
        XCTAssertEqual(tracker.sessionCostUSD, firstCost)
        XCTAssertEqual(tracker.allTimeRequestCount, firstRequests)
        XCTAssertNil(tracker.agentRunUsage, "a failed invocation without usage must remain unavailable")

        let second = try await attempt("second", start: .resume(first.sessionID), context: context)
        let secondUsage = try XCTUnwrap(second.settlement.measurement)
        XCTAssertNotEqual(secondUsage.executionID, firstUsage.executionID)
        XCTAssertEqual(secondUsage.usage.inputTokens, 3)
        XCTAssertEqual(tracker.currentRunInputTokens, 3)
        XCTAssertEqual(tracker.sessionInputTokens, 6)
        XCTAssertEqual(tracker.allTimeRequestCount, firstRequests + 1)
        XCTAssertEqual(try providerRequestCount(root), 2)
        XCTAssertEqual(tracker.sessionCostUSD, firstCost + secondUsage.usage.knownCostUsd, accuracy: 1e-9)
        let duplicateGeneration = UUID()
        manager.activeVMGeneration = duplicateGeneration
        manager.recordSettledRunUsage(second.settlement, generation: duplicateGeneration,
                                     conversationID: manager.draftConversationID, wasCurrentRun: true, tracker: tracker)
        XCTAssertEqual(tracker.sessionInputTokens, 6, "the same canonical invocation settles only once")
    }

    func testRealProviderUsageReachesNativeCardsWithAvailabilityIntact() async throws {
        let model = "claude-sonnet-4-6"
        let counts = ["input_tokens": 1000, "output_tokens": 42,
                      "cache_read_input_tokens": 700, "cache_creation_input_tokens": 40]
        let zero = counts.mapValues { _ in 0 }
        let cohorts: [(name: String, plan: [[String: Any]])] = [
            ("cache", [response(model: model, usage: counts)]),
            ("zero", [response(model: model, usage: zero)]),
            ("missing", [response(model: model, usage: nil)]),
            ("partial", [response(model: model, usage: counts), response(model: model, usage: nil)]),
            ("partial-zero", [response(model: model, usage: zero), response(model: model, usage: nil)])
        ]
        for cohort in cohorts {
            let context = try makeContext(responsePlan: cohort.plan)
            defer { context.close() }
            let first = try await attempt(cohort.name, start: .new, context: context)
            XCTAssertNil(first.failure)
            let firstUsage = try XCTUnwrap(first.settlement.measurement)
            let result: Attempt
            if cohort.plan.count > 1 {
                result = try await attempt("unreported", start: .resume(first.sessionID), context: context)
                XCTAssertNotEqual(result.settlement.measurement?.executionID, firstUsage.executionID)
            } else {
                result = first
            }
            XCTAssertNil(result.failure, "the real native runtime must finish \(cohort.name)")
            let measurement = try XCTUnwrap(result.settlement.measurement)
            XCTAssertEqual(try providerRequestCount(context.root), cohort.plan.count)
            XCTAssertEqual(measurement.usage.callCount, 1, "each native turn owns its own invocation")
            let tracker = context.tracker
            XCTAssertEqual(tracker.sessionRequestCount, cohort.plan.count)
            let card = UsageSessionSummary(tracker: tracker)
            switch cohort.name {
            case "cache":
                XCTAssertEqual(measurement.usage.cacheReadTokens, 700)
                XCTAssertEqual(measurement.usage.cacheWriteTokens, 40)
                XCTAssertGreaterThan(try XCTUnwrap(measurement.usage.costUsd), 0)
                XCTAssertNoThrow(try card.inspect().find(text: "700"))
                XCTAssertNoThrow(try card.inspect().find(text: "40"))
                XCTAssertNoThrow(try card.inspect().find(text: tracker.formattedCost))
            case "zero":
                XCTAssertEqual(measurement.usage.costUsd, 0)
                XCTAssertEqual(tracker.sessionCacheReadTokens, 0)
                XCTAssertEqual(tracker.sessionCacheWriteTokens, 0)
                XCTAssertNoThrow(try card.inspect().find(text: "$0.00"))
                XCTAssertThrowsError(try card.inspect().find(text: SettingsL10n.Costs.notReported))
            case "missing":
                XCTAssertEqual(measurement.usage.usageUnknownCalls, 1)
                XCTAssertNil(measurement.usage.costUsd)
                XCTAssertNil(tracker.sessionCacheReadTokens, "a missing producer field must not become a measured zero")
                XCTAssertNil(tracker.sessionCacheWriteTokens)
                XCTAssertEqual(tracker.formattedSessionInputTokens, SettingsL10n.Costs.notReported)
                XCTAssertNoThrow(try card.inspect().find(text: SettingsL10n.Costs.notReported))
                XCTAssertThrowsError(try card.inspect().find(text: "$0.00"))
            case "partial", "partial-zero":
                XCTAssertNil(measurement.usage.costUsd)
                XCTAssertEqual(measurement.usage.unpricedCalls, 1)
                XCTAssertEqual(measurement.usage.usageUnknownCalls, 1)
                XCTAssertNil(measurement.usage.cacheReadTokens)
                XCTAssertNil(measurement.usage.cacheWriteTokens)
                XCTAssertEqual(tracker.sessionCostUSD, firstUsage.usage.knownCostUsd, accuracy: 1e-9)
                XCTAssertTrue(tracker.formattedCost.hasPrefix("at least "))
                XCTAssertNoThrow(try card.inspect().find(text: tracker.formattedCost))
                let read = cohort.name == "partial" ? "700" : "0"
                let write = cohort.name == "partial" ? "40" : "0"
                XCTAssertNoThrow(try card.inspect().find(text: SettingsL10n.Costs.cacheRead)
                    .parent().find(text: "at least \(read)"))
                XCTAssertNoThrow(try card.inspect().find(text: SettingsL10n.Costs.cacheWrite)
                    .parent().find(text: "at least \(write)"))
            default:
                XCTFail("unhandled native cost cohort")
            }
        }
    }

    private func response(model: String, usage: [String: Int]?) -> [String: Any] {
        var value: [String: Any] = [
            "id": "native-cost-card", "type": "message", "role": "assistant", "model": model,
            "content": [["type": "text", "text": "native cost transport fired"]],
            "stop_reason": "end_turn", "stop_sequence": NSNull()
        ]
        if let usage { value["usage"] = usage }
        return ["model": model, "response": value]
    }

    private struct Attempt {
        let sessionID: String
        let settlement: HarnInvocationUsage
        let failure: String?
    }

    private func providerRequestCount(_ root: URL) throws -> Int {
        try JSONDecoder().decode([String].self, from: Data(contentsOf: root.appendingPathComponent("requests.json"))).count
    }

    private struct Context {
        let binary: String
        let config: HarnVMConfig
        let root: URL
        let pipeline: URL
        let loader: HarnRunSessionViewLoader
        let manager: ConversationManager
        let tracker: CostTracker
        let provider: Process
        let suite: String

        func close() {
            provider.terminate()
            provider.waitUntilExit()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makeContext(responsePlan: [[String: Any]]? = nil) throws -> Context {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let binary = try SubprocessIntegrationTestSupport.requireHarnBinary()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("native-invocation-usage-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
        let pipeline = root.appendingPathComponent("usage.harn")
        try FileManager.default.copyItem(at: fixtures.appendingPathComponent(
            responsePlan == nil ? "invocation-usage.harn" : "native-cost-card-usage.harn"
        ), to: pipeline)
        let plan = responsePlan.map { _ in root.appendingPathComponent("responses.json") }
        if let plan, let responsePlan {
            try JSONSerialization.data(withJSONObject: responsePlan).write(to: plan)
        }
        let provider = try startProvider(fixture: fixtures, root: root, responsePlan: plan)
        var retained = false
        defer {
            if !retained {
                provider.process.terminate()
                provider.process.waitUntilExit()
                try? FileManager.default.removeItem(at: root)
            }
        }
        let providers = root.appendingPathComponent("providers.toml")
        let providerName = responsePlan == nil ? "groq" : "anthropic"
        let configuration = "[providers.\(providerName)]\nbase_url = \"\(provider.endpoint)/v1\"\nauth_style = \"none\"\n"
        try configuration
            .write(to: providers, atomically: true, encoding: .utf8)
        let privacy = root.appendingPathComponent("privacy.json")
        let sandbox = root.appendingPathComponent("sandbox.json")
        try "{}".write(to: sandbox, atomically: true, encoding: .utf8)
        try JSONEncoder().encode(["privacy": PrivacyProfile(inferenceReach: .anyHosted)])
            .write(to: privacy)
        let config = HarnVMConfig(timeoutSeconds: 30, extraEnvironment: [
            "HARN_STATE_DIR": root.appendingPathComponent(".harn").path,
            "HARN_PROJECT_ROOT": root.path,
            "HARN_WORKTREE_DIR": root.path,
            "BURIN_HOME": root.appendingPathComponent("home").path,
            "TUI_CONFIG_DIR": root.appendingPathComponent("config").path,
            "XDG_CONFIG_HOME": root.appendingPathComponent("config").path,
            "BURIN_SANDBOX_CONFIG": sandbox.path,
            "HARN_HOST_PROVIDERS_CONFIG": providers.path,
            "GROQ_BASE_URL": provider.endpoint + "/v1", "GROQ_API_KEY": "synthetic-native-usage-fixture",
            "ANTHROPIC_BASE_URL": provider.endpoint + "/v1", "ANTHROPIC_API_KEY": "synthetic-native-usage-fixture"
        ], sessionEnvironmentPolicy: .isolated, privacyProfilePath: privacy.path)
        let suite = "NativeInvocationUsageTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestUserDefaults.suite(suite))
        let context = Context(binary: binary, config: config, root: root, pipeline: pipeline,
                       loader: HarnRunSessionViewLoader(config: config),
                       manager: ConversationManager(defaults: defaults, workspaceSideEffectsEnabled: false),
                       tracker: CostTracker(defaults: defaults), provider: provider.process, suite: suite)
        retained = true
        return context
    }

    private func startProvider(fixture: URL, root: URL, responsePlan: URL? = nil) throws -> (process: Process, endpoint: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", fixture.appendingPathComponent("privacy-model-server.py").path,
                             root.appendingPathComponent("requests.json").path,
                             String(ProcessInfo.processInfo.processIdentifier)]
        if let responsePlan { process.arguments?.append(responsePlan.path) }
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        var endpoint = Data()
        while let byte = try output.fileHandleForReading.read(upToCount: 1), !byte.isEmpty {
            if byte == Data([10]) { break }
            endpoint.append(byte)
        }
        guard let address = String(data: endpoint, encoding: .utf8), address.hasPrefix("http://127.0.0.1:") else {
            process.terminate()
            process.waitUntilExit()
            throw CocoaError(.fileReadCorruptFile)
        }
        return (process, address)
    }

    private func attempt(
        _ task: String, start: HarnSessionStart, context: Context
    ) async throws -> Attempt {
        let manager = context.manager
        let tracker = context.tracker
        tracker.beginAgentRun()
        let generation = UUID()
        manager.activeVMGeneration = generation
        let settlement = HarnInvocationUsage(projectRoot: context.root.path, loader: context.loader)
        let turn = HarnAgentTurn(binaryPath: context.binary, config: context.config)
        defer { turn.bridge.close() }
        var failure: String?
        do {
            let receipt = try await turn.run(.init(pipelinePath: context.pipeline.path, task: task, projectRoot: context.root.path,
                                                  sessionStart: start, usageSettlement: settlement))
            XCTAssertTrue(receipt.completedNaturally,
                          "exit=\(receipt.exitCode), stop=\(receipt.promptStopReason ?? "none"), "
                            + "terminal=\(String(describing: receipt.terminal)), result=\(String(describing: receipt.hostResult))")
        } catch {
            failure = String(describing: error)
        }
        // The host settles usage after the turn returns, as the native agent loop does.
        await settlement.settle(sessionID: turn.bridge.sessionId)
        manager.recordSettledRunUsage(settlement, generation: generation,
                                     conversationID: manager.draftConversationID, wasCurrentRun: true, tracker: tracker)
        return Attempt(sessionID: try XCTUnwrap(turn.bridge.sessionId), settlement: settlement, failure: failure)
    }
}
