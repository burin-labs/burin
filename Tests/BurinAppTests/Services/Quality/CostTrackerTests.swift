import XCTest
@testable import BurinCore
import ViewInspector
@testable import BurinApp
import AcceptanceSupport

@MainActor
final class CostTrackerTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tracker: CostTracker!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "CostTrackerTests-\(UUID().uuidString)"
        defaults = TestUserDefaults.suite(suiteName)!
        tracker = CostTracker(defaults: defaults)
    }

    override func tearDown() async throws {
        tracker = nil
        defaults = nil
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        suiteName = nil
        try await super.tearDown()
    }

    private func record(
        modelId: String, inputTokens: Int, outputTokens: Int, costUSD: Double,
        cacheReadTokens: Int? = nil, cacheWriteTokens: Int? = nil
    ) {
        var usage = HarnRunViewUsage()
        usage.inputTokens = inputTokens
        usage.outputTokens = outputTokens
        usage.callCount = 1
        usage.costUsd = costUSD
        usage.knownCostUsd = costUSD
        usage.cacheReadTokens = cacheReadTokens
        usage.cacheWriteTokens = cacheWriteTokens
        usage.models = [modelId]
        tracker.recordNativeRunUsage(sourceID: UUID().uuidString, usage: HarnSessionUsage(usage))
    }

    func testTracksSuppliedCostWithoutLookingUpModelPricing() {
        tracker.beginAgentRun()
        tracker.incrementRunStep()
        record(modelId: "private-route", inputTokens: 1334, outputTokens: 42, costUSD: 0.0049)
        record(modelId: "private-route", inputTokens: 100, outputTokens: 20, costUSD: 0.001)
        XCTAssertEqual(tracker.sessionCostUSD, 0.0059, accuracy: 1e-9)
        XCTAssertEqual(tracker.conversationCostUSD, tracker.sessionCostUSD)
        XCTAssertEqual(tracker.currentRunCostUSD, tracker.sessionCostUSD)
        XCTAssertEqual(tracker.allTimeCostUSD, tracker.sessionCostUSD)
        XCTAssertEqual(defaults.double(forKey: "burin_allTimeCostUSD"), tracker.sessionCostUSD)
        XCTAssertEqual(tracker.sessionInputTokens, 1434)
        XCTAssertEqual(tracker.sessionOutputTokens, 62)
        XCTAssertEqual(tracker.allTimeRequestCount, 2)
        XCTAssertEqual(tracker.perModelUsage["private-route"]?.requestCount, 2)
        XCTAssertEqual(tracker.agentRunUsage?.hasPrefix("1.5K tokens, "), true)
    }

    func testUnreportedCacheCountsStayUnavailableAndReportedZeroDoesNot() {
        record(modelId: "m", inputTokens: 10, outputTokens: 5, costUSD: 0.001)
        XCTAssertNil(tracker.sessionCacheReadTokens, "a missing count must not read as a measured zero")
        XCTAssertNil(tracker.sessionCacheWriteTokens)
        XCTAssertEqual(tracker.formattedSessionCacheReadTokens, SettingsL10n.Costs.notReported)
        XCTAssertEqual(tracker.formattedSessionCacheWriteTokens, SettingsL10n.Costs.notReported)

        record(
            modelId: "m", inputTokens: 10, outputTokens: 5, costUSD: 0.001,
            cacheReadTokens: 0, cacheWriteTokens: 0
        )
        XCTAssertEqual(tracker.sessionCacheReadTokens, 0)
        XCTAssertEqual(tracker.sessionCacheWriteTokens, 0)
        XCTAssertEqual(tracker.formattedSessionCacheReadTokens, "at least 0")
        XCTAssertEqual(tracker.formattedSessionCacheWriteTokens, "at least 0")

        record(
            modelId: "other", inputTokens: 10, outputTokens: 5, costUSD: 0.001,
            cacheReadTokens: 700, cacheWriteTokens: 40
        )
        record(modelId: "third", inputTokens: 1, outputTokens: 1, costUSD: 0)
        XCTAssertEqual(tracker.sessionCacheReadTokens, 700)
        XCTAssertEqual(tracker.sessionCacheWriteTokens, 40)
        XCTAssertEqual(tracker.formattedSessionCacheReadTokens, "at least 700")
        XCTAssertEqual(tracker.formattedSessionCacheWriteTokens, "at least 40")
        XCTAssertNil(tracker.perModelUsage["third"]?.cacheReadTokens)
    }

    func testMeasuredZeroStillRecordsTokens() {
        record(modelId: "local", inputTokens: 100, outputTokens: 20, costUSD: 0)
        XCTAssertEqual(tracker.sessionCostUSD, 0)
        XCTAssertEqual(tracker.sessionInputTokens, 100)
        XCTAssertEqual(tracker.sessionRequestCount, 1)
    }

    func testExternalUsageRecordsOnlyIncreasingDeltas() {
        tracker.beginAgentRun()
        tracker.recordExternalCost(sourceID: "task-1", totalCostUSD: 0.10, inputTokens: 100, outputTokens: 20)
        tracker.recordExternalCost(sourceID: "task-1", totalCostUSD: 0.12, inputTokens: 120, outputTokens: 30)
        tracker.recordExternalCost(sourceID: "task-1", totalCostUSD: 0.11, inputTokens: 110, outputTokens: 25)
        XCTAssertEqual(tracker.sessionCostUSD, 0.12, accuracy: 1e-9)
        XCTAssertEqual(tracker.conversationInputTokens, 120)
        XCTAssertEqual(tracker.currentRunOutputTokens, 30)
    }

    func testUnchangedExternalUsageDoesNotRestoreReportedCostAfterReset() {
        tracker.beginAgentRun()
        tracker.recordExternalCost(sourceID: "task", totalCostUSD: 0.10, inputTokens: 100, outputTokens: 20)
        tracker.resetSession()
        tracker.recordExternalCost(sourceID: "task", totalCostUSD: 0.10, inputTokens: 100, outputTokens: 20)

        XCTAssertEqual(tracker.formattedCost, SettingsL10n.Costs.notReported)
        XCTAssertEqual(tracker.formattedConversationCost, SettingsL10n.Costs.notReported)
        XCTAssertEqual(tracker.sessionCostUSD, 0)
        XCTAssertEqual(tracker.allTimeCostUSD, 0.10, accuracy: 1e-9)

        tracker.recordExternalCost(sourceID: "task", totalCostUSD: 0.15, inputTokens: 150, outputTokens: 30)
        XCTAssertEqual(tracker.sessionCostUSD, 0.05, accuracy: 1e-9)
        XCTAssertEqual(tracker.formattedCost, "$0.05")
    }

    func testNewAgentRunKeepsExternalUsageDeduplication() {
        tracker.beginAgentRun()
        tracker.recordExternalCost(sourceID: "task", totalCostUSD: 0.10, inputTokens: 100, outputTokens: 20)
        tracker.beginAgentRun()
        tracker.recordExternalCost(sourceID: "task", totalCostUSD: 0.10, inputTokens: 100, outputTokens: 20)

        XCTAssertEqual(tracker.sessionCostUSD, 0.10, accuracy: 1e-9)
        XCTAssertEqual(tracker.allTimeCostUSD, 0.10, accuracy: 1e-9)
        XCTAssertEqual(tracker.currentRunCostUSD, 0)
        XCTAssertNil(tracker.agentRunUsage)

        tracker.recordExternalCost(sourceID: "task", totalCostUSD: 0.15, inputTokens: 150, outputTokens: 30)
        XCTAssertEqual(tracker.currentRunCostUSD, 0.05, accuracy: 1e-9)
        XCTAssertEqual(tracker.sessionCostUSD, 0.15, accuracy: 1e-9)
        XCTAssertEqual(tracker.currentRunInputTokens, 50)
    }

    func testFirstExternalReportedZeroRemainsAMeasurement() {
        tracker.beginAgentRun()
        tracker.recordExternalCost(sourceID: "free-task", totalCostUSD: 0)
        XCTAssertEqual(tracker.formattedCost, "$0.00")
        XCTAssertEqual(tracker.formattedConversationCost, "$0.00")
        tracker.resetAllTime()
        tracker.recordExternalCost(sourceID: "free-task", totalCostUSD: 0)
        XCTAssertEqual(tracker.formattedAllTimeCost, SettingsL10n.Costs.notReported)
    }

    func testCanonicalRunUsageReachesNativeCardsWithoutInventingCounts() async throws {
        let manager = ConversationManager(defaults: defaults, workspaceSideEffectsEnabled: false)
        let generation = UUID()
        manager.activeVMGeneration = generation
        func settle(_ payload: String, sourceID: String) async {
            let json = #"{"schema":"harn.run_view.v1","schema_version":1,"evidence":{"execution_id":"\#(sourceID)"},"usage":\#(payload)}"#
            let loader = HarnRunSessionViewLoader(
                binaryResolver: { _ in "/fixture" },
                commandRunner: { _, arguments, _, _, _ in
                    guard arguments == ["runs", "view", "--from-session", sourceID, "--session-root", "/fixture", "--json"] else {
                        return HarnRunSessionViewProcessResult(stdout: "", stderr: "wrong session query", exitCode: 1)
                    }
                    return HarnRunSessionViewProcessResult(stdout: json, stderr: "", exitCode: 0)
                }
            )
            let settlement = HarnInvocationUsage(projectRoot: "/fixture", loader: loader)
            await settlement.prepare(sessionID: sourceID, sessionStart: .new)
            await settlement.settle(sessionID: sourceID)
            manager.recordSettledRunUsage(
                settlement, generation: generation,
                conversationID: manager.draftConversationID, wasCurrentRun: true, tracker: tracker
            )
        }

        await settle(#"{"input_tokens":0,"output_tokens":0,"call_count":0,"cost_usd":null,"known_cost_usd":0,"total_cost":0,"cache_read_tokens":null,"cache_write_tokens":null}"#, sourceID: "missing")
        XCTAssertNil(tracker.sessionCacheReadTokens)
        XCTAssertNil(tracker.sessionCacheWriteTokens)
        XCTAssertEqual(tracker.formattedCost, SettingsL10n.Costs.notReported)
        XCTAssertEqual(tracker.formattedSessionInputTokens, SettingsL10n.Costs.notReported)
        XCTAssertEqual(tracker.formattedSessionRequestCount, SettingsL10n.Costs.notReported)
        XCTAssertNoThrow(try UsageSessionSummary(tracker: tracker).inspect().find(text: SettingsL10n.Costs.notReported))

        tracker.resetSession()
        await settle(#"{"input_tokens":0,"output_tokens":0,"call_count":1,"cost_usd":0,"known_cost_usd":0,"cache_read_tokens":0,"cache_write_tokens":0}"#, sourceID: "zero")
        XCTAssertEqual(tracker.sessionCacheReadTokens, 0)
        XCTAssertEqual(tracker.sessionCacheWriteTokens, 0)
        XCTAssertEqual(tracker.formattedCost, "$0.00")
        XCTAssertEqual(tracker.formattedSessionInputTokens, "0")
        let zeroCard = UsageSessionSummary(tracker: tracker)
        XCTAssertNoThrow(try zeroCard.inspect().find(text: "$0.00"))
        XCTAssertThrowsError(try zeroCard.inspect().find(text: SettingsL10n.Costs.notReported))

        tracker.resetSession()
        await settle(#"{"input_tokens":321,"output_tokens":9,"call_count":1,"cost_usd":0,"known_cost_usd":0,"models":["mock"]}"#, sourceID: "single-model")
        XCTAssertEqual(tracker.perModelUsage["mock"]?.inputTokens, 321)
        XCTAssertEqual(tracker.sessionInputTokens, 321, "the model breakdown must not be counted twice")

        tracker.resetSession()
        let partial = #"{"input_tokens":1000,"output_tokens":42,"call_count":2,"cost_usd":null,"known_cost_usd":0.02,"unpriced_calls":1,"cache_read_tokens":700,"cache_write_tokens":40}"#
        await settle(partial, sourceID: "partial")
        await settle(partial, sourceID: "partial")
        XCTAssertEqual(tracker.sessionCacheReadTokens, 700)
        XCTAssertEqual(tracker.sessionCacheWriteTokens, 40)
        XCTAssertEqual(tracker.sessionInputTokens, 1000)
        XCTAssertEqual(tracker.sessionRequestCount, 2)
        XCTAssertEqual(tracker.sessionCostUSD, 0.02, accuracy: 1e-9)
        XCTAssertTrue(tracker.perModelUsage.isEmpty, "do not attribute a partial total to a model")
        XCTAssertEqual(tracker.formattedConversationCost, "at least $0.02")
        XCTAssertEqual(tracker.formattedAllTimeCost, "at least $0.02")
        XCTAssertEqual(CostTracker(defaults: defaults).formattedAllTimeCost, "at least $0.02")
        let card = UsageSessionSummary(tracker: tracker)
        XCTAssertNoThrow(try card.inspect().find(text: "700"))
        XCTAssertNoThrow(try card.inspect().find(text: "40"))
        XCTAssertNoThrow(try card.inspect().find(text: "at least $0.02"))

        tracker.resetSession()
        await settle(#"{"input_tokens":0,"output_tokens":0,"call_count":1,"cost_usd":null,"known_cost_usd":0,"usage_unknown_calls":1,"unpriced_calls":1}"#, sourceID: "unknown")
        XCTAssertEqual(tracker.formattedSessionInputTokens, SettingsL10n.Costs.notReported)
        XCTAssertEqual(tracker.formattedCost, "at least $0.00")
        tracker.resetAllTime()
        XCTAssertEqual(tracker.formattedAllTimeCost, SettingsL10n.Costs.notReported)
    }

    func testResetsPreserveOnlyTheirIntendedScope() {
        record(modelId: "route", inputTokens: 1000, outputTokens: 50, costUSD: 0.25)
        tracker.resetConversation()
        XCTAssertEqual(tracker.conversationInputTokens, 0)
        XCTAssertEqual(tracker.sessionCostUSD, 0.25)
        tracker.beginAgentRun()
        XCTAssertNil(tracker.agentRunUsage)
        tracker.resetSession()
        XCTAssertEqual(tracker.sessionCostUSD, 0)
        XCTAssertTrue(tracker.perModelUsage.isEmpty)
        XCTAssertEqual(tracker.allTimeCostUSD, 0.25)
        XCTAssertEqual(tracker.allTimeRequestCount, 1)
        tracker.resetAllTime()
        XCTAssertEqual(tracker.allTimeCostUSD, 0)
        XCTAssertEqual(tracker.allTimeRequestCount, 0)
    }

    func testStoppedRunUsageDoesNotLeakIntoANewConversationOrRun() async {
        let manager = ConversationManager(defaults: defaults, workspaceSideEffectsEnabled: false)
        let originalConversation = manager.draftConversationID
        let loader = HarnRunSessionViewLoader(
            binaryResolver: { _ in "/fixture" },
            commandRunner: { _, arguments, _, _, _ in
                HarnRunSessionViewProcessResult(
                    stdout: #"{"schema":"harn.run_view.v1","schema_version":1,"evidence":{"execution_id":"\#(arguments[3])"},"usage":{"input_tokens":20,"output_tokens":5,"call_count":1,"cost_usd":0.02,"known_cost_usd":0.02}}"#,
                    stderr: "", exitCode: 0
                )
            }
        )
        func settle(_ sessionID: String) async {
            let settlement = HarnInvocationUsage(projectRoot: "/fixture", loader: loader)
            await settlement.prepare(sessionID: sessionID, sessionStart: .new)
            await settlement.settle(sessionID: sessionID)
            manager.recordSettledRunUsage(settlement, generation: UUID(), conversationID: originalConversation, wasCurrentRun: false, tracker: tracker)
        }
        await settle("stopped")
        XCTAssertEqual(tracker.sessionCostUSD, 0.02, accuracy: 1e-9)
        XCTAssertEqual(tracker.conversationCostUSD, 0.02, accuracy: 1e-9)
        XCTAssertEqual(tracker.currentRunCostUSD, 0)

        manager.draftConversationID = UUID()
        await settle("stopped-before-switch")
        XCTAssertEqual(tracker.sessionCostUSD, 0.04, accuracy: 1e-9)
        XCTAssertEqual(tracker.conversationCostUSD, 0.02, accuracy: 1e-9)
        XCTAssertEqual(tracker.currentRunCostUSD, 0)

        manager.activeVMGeneration = UUID()
        await settle("superseded")
        XCTAssertEqual(tracker.sessionCostUSD, 0.04, accuracy: 1e-9, "a newer run may already own this session")
    }

    func testDisplayPreferencesPersist() {
        XCTAssertTrue(tracker.showCostInChat)
        tracker.showCostInChat = false
        XCTAssertFalse(defaults.bool(forKey: "burin_showCostInChat"))
        XCTAssertEqual(CostTracker.formatTokenCount(1500), "1.5K")
    }
}
