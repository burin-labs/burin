import XCTest
@testable import BurinApp
import BurinCore
import AcceptanceSupport

@MainActor
final class InlineCompletionPolicyTests: XCTestCase {

    private var defaults: UserDefaults!
    private var suiteName: String!
    private var temporaryRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "burin.inlineCompletionPolicy.tests.\(UUID().uuidString)"
        defaults = TestUserDefaults.suite(suiteName)!
        temporaryRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("burin-inline-policy-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporaryRoot.appendingPathComponent(".burin", isDirectory: true),
            withIntermediateDirectories: true
        )
    }

    override func tearDown() async throws {
        UserDefaults().removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: temporaryRoot)
        defaults = nil
        suiteName = nil
        temporaryRoot = nil
        try await super.tearDown()
    }

    func testLatencyBudgetDefaultsTo200() {
        XCTAssertEqual(InlineCompletionPolicy.latencyBudgetMs(defaults: defaults), 200)
    }

    func testLatencyBudgetClampedToRange() {
        InlineCompletionPolicy.setLatencyBudgetMs(5, defaults: defaults)
        XCTAssertEqual(InlineCompletionPolicy.latencyBudgetMs(defaults: defaults), 50)

        InlineCompletionPolicy.setLatencyBudgetMs(9_999, defaults: defaults)
        XCTAssertEqual(InlineCompletionPolicy.latencyBudgetMs(defaults: defaults), 500)
    }

    func testCostCapZeroMeansNoCap() {
        XCTAssertFalse(InlineCompletionPolicy.isCostCapBlocking(defaults: defaults, telemetry: GhostTextTelemetry()))
    }

    func testCostCapTriggersWhenExceeded() {
        let telemetry = GhostTextTelemetry()
        telemetry.recordCacheHit(latencyMs: 1)
        telemetry.recordModelResult(GhostTextModelTelemetryResult(
            suggestion: "expensive completion text payload",
            usage: .init(
                inputTokens: 100, outputTokens: 4, cacheReadTokens: 0, cacheWriteTokens: 0,
                costUSD: 0.001, knownCostUSD: 0.001, providerCallCount: 1,
                unpricedCalls: 0, usageUnknownCalls: 0, accountingStatus: .reported
            ),
            latencyMs: 80,
            timedOut: false
        ))
        InlineCompletionPolicy.setCostCapPer1kUSD(0.000001, defaults: defaults)
        XCTAssertTrue(InlineCompletionPolicy.isCostCapBlocking(defaults: defaults, telemetry: telemetry))
    }

    func testConfiguredCostCapAllowsFirstRequestAndMeasuredZero() {
        let telemetry = GhostTextTelemetry()
        XCTAssertFalse(InlineCompletionPolicy.isCostCapBlocking(cap: 0.01, telemetry: telemetry))
        telemetry.recordModelResult(.init(suggestion: nil, usage: .noInference, latencyMs: 1, timedOut: false))
        XCTAssertFalse(InlineCompletionPolicy.isCostCapBlocking(cap: 0.01, telemetry: telemetry))
    }

    func testConfiguredCostCapBlocksUnreportedAttemptsWithoutShownSuggestions() {
        let telemetry = GhostTextTelemetry()
        telemetry.recordModelResult(.init(suggestion: nil, usage: nil, latencyMs: 1, timedOut: true))
        XCTAssertTrue(InlineCompletionPolicy.isCostCapBlocking(cap: 0.01, telemetry: telemetry))
        XCTAssertFalse(InlineCompletionPolicy.isCostCapBlocking(cap: 0, telemetry: telemetry))
    }

    func testReplayModeRoundTrips() {
        InlineCompletionPolicy.setReplayMode(.metadataOnly, defaults: defaults)
        XCTAssertEqual(InlineCompletionPolicy.replayMode(defaults: defaults), .metadataOnly)
        InlineCompletionPolicy.setReplayMode(.off, defaults: defaults)
        XCTAssertEqual(InlineCompletionPolicy.replayMode(defaults: defaults), .off)
    }

    func testTrustEmitDefaultsToOn() {
        XCTAssertTrue(InlineCompletionPolicy.trustEmitEnabled(defaults: defaults))
        InlineCompletionPolicy.setTrustEmitEnabled(false, defaults: defaults)
        XCTAssertFalse(InlineCompletionPolicy.trustEmitEnabled(defaults: defaults))
    }

    func testDefaultOnLanguagesSucceedWithoutOverride() {
        XCTAssertTrue(InlineCompletionPolicy.isLanguageEnabled("rust", defaults: defaults))
        XCTAssertTrue(InlineCompletionPolicy.isLanguageEnabled("Swift", defaults: defaults))
        XCTAssertTrue(InlineCompletionPolicy.isLanguageEnabled("typescript", defaults: defaults))
        XCTAssertTrue(InlineCompletionPolicy.isLanguageEnabled("python", defaults: defaults))
    }

    func testMarkdownDefaultsToOff() {
        XCTAssertFalse(InlineCompletionPolicy.isLanguageEnabled("markdown", defaults: defaults))
    }

    func testPerLanguageOverrideTakesPrecedence() {
        InlineCompletionPolicy.setLanguageOverride("markdown", enabled: true, defaults: defaults)
        XCTAssertTrue(InlineCompletionPolicy.isLanguageEnabled("markdown", defaults: defaults))

        InlineCompletionPolicy.setLanguageOverride("rust", enabled: false, defaults: defaults)
        XCTAssertFalse(InlineCompletionPolicy.isLanguageEnabled("rust", defaults: defaults))

        InlineCompletionPolicy.setLanguageOverride("rust", enabled: nil, defaults: defaults)
        XCTAssertTrue(InlineCompletionPolicy.isLanguageEnabled("rust", defaults: defaults))
    }

    func testDisabledLanguagesCSVRespected() {
        CompletionModelSettings.saveDisabledLanguagesText("kotlin, dart", defaults: defaults)
        XCTAssertFalse(InlineCompletionPolicy.isLanguageEnabled("kotlin", defaults: defaults))
        XCTAssertFalse(InlineCompletionPolicy.isLanguageEnabled("dart", defaults: defaults))
        XCTAssertTrue(InlineCompletionPolicy.isLanguageEnabled("typescript", defaults: defaults))
    }

    func testIsLocalProviderClassification() {
        XCTAssertTrue(InlineCompletionPolicy.isLocalProvider(.ollama))
        XCTAssertTrue(InlineCompletionPolicy.isLocalProvider(.llamacpp))
        XCTAssertTrue(InlineCompletionPolicy.isLocalProvider(.local))
        XCTAssertTrue(InlineCompletionPolicy.isLocalProvider(.mlx))
        XCTAssertFalse(InlineCompletionPolicy.isLocalProvider(.anthropic))
        XCTAssertFalse(InlineCompletionPolicy.isLocalProvider(.openai))
        XCTAssertFalse(InlineCompletionPolicy.isLocalProvider(.openrouter))
        XCTAssertFalse(InlineCompletionPolicy.isLocalProvider(.vercelAIGateway))
        XCTAssertFalse(InlineCompletionPolicy.isLocalProvider(.together))
    }

    func testProjectGovernanceBlocksRemoteProviders() throws {
        try writeProjectPolicy("""
        {
          "allowRemoteModels": false,
          "promptRecording": "metadata"
        }
        """)
        let policy = InlineCompletionPolicy.effectiveGovernance(
            projectRoot: temporaryRoot.path,
            defaults: defaults,
            environment: [:],
            burinDirectory: temporaryRoot.appendingPathComponent(".burin").path
        )

        let decision = InlineCompletionPolicy.decision(
            policy: policy,
            language: "swift",
            route: CompletionModelRoute(provider: .openai, modelID: "gpt-coder"),
            promptChars: 100,
            hasCodebaseContext: false
        )

        XCTAssertFalse(decision.allowed)
        XCTAssertEqual(decision.reasonCode, "remote_models_blocked")
        XCTAssertEqual(policy.replayMode, .metadataOnly)
    }

    func testEnvironmentGovernanceProviderAllowList() {
        let policy = InlineCompletionPolicy.effectiveGovernance(
            projectRoot: temporaryRoot.path,
            defaults: defaults,
            environment: ["BURIN_COMPLETION_ALLOWED_PROVIDERS": "ollama"],
            burinDirectory: temporaryRoot.appendingPathComponent(".burin").path
        )

        let allowed = InlineCompletionPolicy.decision(
            policy: policy,
            language: "swift",
            route: CompletionModelRoute(provider: .ollama, modelID: "qwen"),
            promptChars: 100,
            hasCodebaseContext: false
        )
        let blocked = InlineCompletionPolicy.decision(
            policy: policy,
            language: "swift",
            route: CompletionModelRoute(provider: .anthropic, modelID: "claude"),
            promptChars: 100,
            hasCodebaseContext: false
        )

        XCTAssertTrue(allowed.allowed)
        XCTAssertFalse(blocked.allowed)
        XCTAssertEqual(blocked.reasonCode, "provider_blocked")
    }

    func testEnvironmentGovernanceLanguageDenyList() {
        let policy = InlineCompletionPolicy.effectiveGovernance(
            projectRoot: temporaryRoot.path,
            defaults: defaults,
            environment: ["BURIN_COMPLETION_DENIED_LANGUAGES": "swift"],
            burinDirectory: temporaryRoot.appendingPathComponent(".burin").path
        )

        let decision = InlineCompletionPolicy.decision(
            policy: policy,
            language: "Swift",
            route: CompletionModelRoute(provider: .ollama, modelID: "qwen"),
            promptChars: 100,
            hasCodebaseContext: false
        )

        XCTAssertFalse(decision.allowed)
        XCTAssertEqual(decision.reasonCode, "language_blocked")
    }

    func testEnvironmentGovernanceModelAllowListKeepsModelNamesLiteral() {
        let policy = InlineCompletionPolicy.effectiveGovernance(
            projectRoot: temporaryRoot.path,
            defaults: defaults,
            environment: ["BURIN_COMPLETION_ALLOWED_MODELS": "Org/Model.V1"],
            burinDirectory: temporaryRoot.appendingPathComponent(".burin").path
        )

        let allowed = InlineCompletionPolicy.decision(
            policy: policy,
            language: "swift",
            route: CompletionModelRoute(provider: .ollama, modelID: "org/model.v1"),
            promptChars: 100,
            hasCodebaseContext: false
        )
        let blocked = InlineCompletionPolicy.decision(
            policy: policy,
            language: "swift",
            route: CompletionModelRoute(provider: .ollama, modelID: "qwen"),
            promptChars: 100,
            hasCodebaseContext: false
        )

        XCTAssertTrue(allowed.allowed)
        XCTAssertFalse(blocked.allowed)
        XCTAssertEqual(blocked.reasonCode, "model_blocked")
    }

    func testGovernancePromptSizeGate() throws {
        try writeProjectPolicy(#"{"maxPromptChars": 16}"#)
        let policy = InlineCompletionPolicy.effectiveGovernance(
            projectRoot: temporaryRoot.path,
            defaults: defaults,
            environment: [:],
            burinDirectory: temporaryRoot.appendingPathComponent(".burin").path
        )

        let decision = InlineCompletionPolicy.decision(
            policy: policy,
            language: "swift",
            route: CompletionModelRoute(provider: .ollama, modelID: "qwen"),
            promptChars: 64,
            hasCodebaseContext: false
        )

        XCTAssertFalse(decision.allowed)
        XCTAssertEqual(decision.reasonCode, "prompt_too_large")
    }

    func testGovernanceCanBlockCodebaseContext() throws {
        try writeProjectPolicy(#"{"allowCodebaseContext": false}"#)
        let policy = InlineCompletionPolicy.effectiveGovernance(
            projectRoot: temporaryRoot.path,
            defaults: defaults,
            environment: [:],
            burinDirectory: temporaryRoot.appendingPathComponent(".burin").path
        )

        let decision = InlineCompletionPolicy.decision(
            policy: policy,
            language: "swift",
            route: CompletionModelRoute(provider: .ollama, modelID: "qwen"),
            promptChars: 100,
            hasCodebaseContext: true
        )

        XCTAssertFalse(decision.allowed)
        XCTAssertEqual(decision.reasonCode, "codebase_context_blocked")
    }

    private func writeProjectPolicy(_ body: String) throws {
        let url = temporaryRoot
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent(InlineCompletionPolicy.policyFileName, isDirectory: false)
        try body.data(using: .utf8)?.write(to: url)
    }
}
