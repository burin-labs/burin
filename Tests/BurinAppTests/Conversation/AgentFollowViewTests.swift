import Foundation
import SwiftUI
import ViewInspector
import XCTest
@testable import BurinApp
import AcceptanceSupport

@MainActor
final class AgentFollowViewTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "AgentFollowViewTests-\(UUID().uuidString)"
        defaults = TestUserDefaults.suite(suiteName)!
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        try await super.tearDown()
    }

    func testHiddenWhenNotActionableEvenWithDefaultAutoOpenChecked() throws {
        let state = AgentFollowState(projectRoot: "", defaults: defaults)
        XCTAssertTrue(state.autoOpen)
        XCTAssertFalse(state.isFollowing)

        let view = AgentFollowView(state: state, isActionable: false)
        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }

        XCTAssertFalse(texts.contains(L10n.AgentFollow.followLabel))
        XCTAssertFalse(texts.contains(L10n.AgentFollow.openInEditorLabel))
        XCTAssertThrowsError(try view.inspect().find(viewWithAccessibilityIdentifier: "agent-follow-controls"))
    }

    func testFreshActionableMenuShowsFileTrackingWithoutOpenInEditor() throws {
        let state = AgentFollowState(projectRoot: "/repo", defaults: defaults)
        let view = AgentFollowView(state: state, isActionable: true)

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains(L10n.AgentFollow.followLabel))
        XCTAssertFalse(texts.contains(L10n.AgentFollow.openInEditorLabel))
        XCTAssertFalse(texts.contains("Auto-open"))

        _ = try view.inspect().find(viewWithAccessibilityIdentifier: "agent-follow-controls")
        XCTAssertEqual(try view.inspect().findAll(ViewType.Toggle.self).count, 1)
    }

    func testEnablingFollowProgressivelyDisclosesOpenInEditor() throws {
        let state = AgentFollowState(projectRoot: "/repo", defaults: defaults)
        state.autoOpen = true
        let view = AgentFollowView(state: state, isActionable: true)

        var texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertFalse(texts.contains(L10n.AgentFollow.openInEditorLabel))

        state.isFollowing = true
        texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains(L10n.AgentFollow.followLabel))
        XCTAssertTrue(texts.contains(L10n.AgentFollow.openInEditorLabel))
        XCTAssertTrue(texts.contains(L10n.AgentFollow.waitingForActivity))

        let toggles = try view.inspect().findAll(ViewType.Toggle.self)
        XCTAssertEqual(toggles.count, 2)
    }

    func testHelpControlsExposeMouseAndKeyboardAccessibleCopy() throws {
        let state = AgentFollowState(projectRoot: "/repo", defaults: defaults)
        state.isFollowing = true
        let view = AgentFollowView(state: state, isActionable: true)

        let followToggle = try view.inspect().find(
            ViewType.Toggle.self,
            where: { (try? $0.accessibilityLabel().string()) == L10n.AgentFollow.followLabel }
        )
        XCTAssertEqual(try followToggle.accessibilityHint().string(), L10n.AgentFollow.followAccessibilityHint)

        let openToggle = try view.inspect().find(
            ViewType.Toggle.self,
            where: { (try? $0.accessibilityLabel().string()) == L10n.AgentFollow.openInEditorLabel }
        )
        XCTAssertEqual(try openToggle.accessibilityHint().string(), L10n.AgentFollow.openInEditorAccessibilityHint)

        let menu = try view.inspect().find(viewWithAccessibilityIdentifier: "agent-follow-controls")
        XCTAssertEqual(try menu.accessibilityLabel().string(), L10n.AgentFollow.followLabel)
    }
}
