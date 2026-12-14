import XCTest
import BurinCore
@testable import BurinApp
import AcceptanceSupport

/// The IDE half of bc#8376.
///
/// `buildVMConfig` omitted `spendingLimits`, so `HarnVMConfig` took its empty
/// default, `HarnVMBridge.sendConfiguredSpendingLimits` guarded out, and no
/// `session/set_budget` was ever sent. Every IDE conversation ran with no spend
/// ceiling at all. These assert at the assembly seam, which is the only place
/// the omission was visible: a green transcript or a rendered usage line proves
/// nothing about whether a ceiling was armed.
@MainActor
final class ConversationSpendCeilingTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "ConversationSpendCeilingTests-\(UUID().uuidString)"
        defaults = TestUserDefaults.suite(suiteName)!
    }

    override func tearDown() async throws {
        defaults = nil
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        suiteName = nil
        try await super.tearDown()
    }

    private func assembledConfig() -> HarnVMConfig {
        let manager = ConversationManager(defaults: defaults)
        var environment: [String: String] = [:]
        return manager.buildVMConfig(
            maxDuration: 300,
            projectRoot: NSTemporaryDirectory(),
            llmEnvironment: &environment,
            executionPlan: TestbenchRunSettingsStore.shared.executionPlan(
                projectRoot: NSTemporaryDirectory()
            )
        )
    }

    /// The falsifier. On the pre-fix code this reads `nil`, because the
    /// conversation path never constructed a spending policy at all.
    func testTheAssembledVMConfigCarriesAResolvedSpendCeiling() {
        let assembled = assembledConfig()
        XCTAssertNotNil(
            assembled.spendingLimits.maxCostUsd,
            "the IDE must arm a spend ceiling; a nil cap is the pre-fix behavior where session/set_budget was never sent"
        )
    }

    /// The ceiling is a read-back of the resolved machine settings, not a
    /// literal invented at the assembly seam. An assertion that the field is
    /// merely non-nil would pass on any hardcoded number.
    func testTheAssembledCeilingEqualsTheResolvedMachineSetting() {
        let expected = AgentSettings.load().spendingLimits.resolved
        let assembled = assembledConfig()
        XCTAssertEqual(assembled.spendingLimits.maxCostUsd, expected.maxCostUsd)
        XCTAssertEqual(assembled.spendingLimits.maxTokens, expected.maxTokens)
    }

    func testNativeTurnsAreInteractiveWithBoundedTransportRequests() {
        let assembled = assembledConfig()
        XCTAssertEqual(assembled.turnLifetime, .interactive)
        XCTAssertEqual(assembled.timeoutSeconds, 300)
    }
}
