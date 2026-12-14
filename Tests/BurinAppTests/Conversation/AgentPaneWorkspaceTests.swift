import XCTest
@testable import BurinApp
import AcceptanceSupport

@MainActor
final class AgentPaneWorkspaceTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "AgentPaneWorkspaceTests-\(UUID().uuidString)"
        defaults = TestUserDefaults.suite(suiteName)!
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        try await super.tearDown()
    }

    func testLayoutPresetCreatesRequestedPaneCount() {
        let workspace = AgentPaneWorkspace(
            primaryConversation: ConversationManager(defaults: defaults),
            defaults: defaults
        )

        workspace.applyLayoutPreset(.twoByTwo, makePane: makePane(index:))

        XCTAssertEqual(workspace.layoutPreset, .twoByTwo)
        XCTAssertEqual(workspace.visiblePanes.count, 4)
        XCTAssertEqual(workspace.visiblePanes.map(\.title), ["Agent 1", "Agent 2", "Agent 3", "Agent 4"])
    }

    func testAppendingThirdPaneUsesThreeColumnLayout() {
        let workspace = AgentPaneWorkspace(
            primaryConversation: ConversationManager(defaults: defaults),
            defaults: defaults
        )

        workspace.appendPane(makePane(index: 2))
        workspace.appendPane(makePane(index: 3))

        XCTAssertEqual(workspace.layoutPreset, .threeByOne)
        XCTAssertEqual(workspace.visiblePanes.count, 3)
    }

    func testFocusNavigationWrapsAcrossVisiblePanes() {
        let workspace = AgentPaneWorkspace(
            primaryConversation: ConversationManager(defaults: defaults),
            defaults: defaults
        )
        workspace.applyLayoutPreset(.threeByOne, makePane: makePane(index:))

        XCTAssertEqual(workspace.focusedPaneIndex, 0)
        XCTAssertEqual(workspace.focusNextPane()?.title, "Agent 2")
        XCTAssertEqual(workspace.focusNextPane()?.title, "Agent 3")
        XCTAssertEqual(workspace.focusNextPane()?.title, "Agent 1")
        XCTAssertEqual(workspace.focusPreviousPane()?.title, "Agent 3")
    }

    func testClosePanePreservesPrimaryAndShrinksLayout() {
        let workspace = AgentPaneWorkspace(
            primaryConversation: ConversationManager(defaults: defaults),
            defaults: defaults
        )
        workspace.applyLayoutPreset(.twoByTwo, makePane: makePane(index:))

        workspace.closePane(workspace.visiblePanes[0].id)
        XCTAssertEqual(workspace.visiblePanes.count, 4)
        XCTAssertEqual(workspace.visiblePanes[0].title, "Agent 1")

        workspace.closePane(workspace.visiblePanes[3].id)
        XCTAssertEqual(workspace.visiblePanes.count, 3)
        XCTAssertEqual(workspace.layoutPreset, .threeByOne)
    }

    func testIsolationTierPersists() {
        let primary = ConversationManager(defaults: defaults)
        let workspace = AgentPaneWorkspace(primaryConversation: primary, defaults: defaults)

        workspace.isolationTier = .worktreePerPane

        XCTAssertTrue(primary.worktreePerPane)

        let restoredPrimary = ConversationManager(defaults: defaults)
        let restored = AgentPaneWorkspace(primaryConversation: restoredPrimary, defaults: defaults)
        XCTAssertEqual(restored.isolationTier, .worktreePerPane)
        XCTAssertTrue(restoredPrimary.worktreePerPane)
    }

    func testUsageSummaryRollsUpVisiblePaneState() {
        let primary = ConversationManager(defaults: defaults)
        primary.runtimeState.estimatedTokensUsed = 120
        let workspace = AgentPaneWorkspace(primaryConversation: primary, defaults: defaults)
        workspace.applyLayoutPreset(.twoByOne, makePane: makePane(index:))
        workspace.visiblePanes[1].conversation.runtimeState.estimatedTokensUsed = 80
        workspace.visiblePanes[1].conversation.isProcessing = true

        let summary = workspace.usageSummary(costUSD: 0.012)

        XCTAssertEqual(summary.paneCount, 2)
        XCTAssertEqual(summary.runningPaneCount, 1)
        XCTAssertEqual(summary.tokenCount, 200)
        XCTAssertEqual(summary.costUSD, 0.012)
    }

    private func makePane(index: Int) -> AgentPaneSession {
        AgentPaneSession(
            title: "Agent \(index)",
            conversation: ConversationManager(defaults: defaults)
        )
    }
}
