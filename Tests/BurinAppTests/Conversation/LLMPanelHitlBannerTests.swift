import Foundation
import ViewInspector
import XCTest
@testable import BurinApp
import AcceptanceSupport

@MainActor
final class LLMPanelHitlBannerTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "LLMPanelHitlBannerTests-\(UUID().uuidString)"
        defaults = TestUserDefaults.suite(suiteName)!
    }

    override func tearDown() async throws {
        defaults = nil
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        suiteName = nil
        try await super.tearDown()
    }

    func testHitlPendingBannerShowsCountAndInvokesAction() throws {
        var didOpenInbox = false
        let view = LLMPanelView.HitlPendingBanner(count: 3, action: { didOpenInbox = true })

        XCTAssertNoThrow(try view.inspect().find(text: "3"))

        try view.inspect().find(ViewType.Button.self).tap()
        XCTAssertTrue(didOpenInbox)
    }

    func testPanelHeaderShowsHitlBannerWhenPendingRequestsExist() async throws {
        let projectRoot = "/tmp/hitl-header"
        let store = HarnOrchestratorSidebarStore()
        store.configure(projectRoot: projectRoot)
        postHitlRequest(id: "hitl-one", requestedAt: "2026-04-19T20:00:00Z", projectRoot: projectRoot)
        postHitlRequest(id: "hitl-two", requestedAt: "2026-04-19T20:01:00Z", projectRoot: projectRoot)
        await Task.yield()

        let view = LLMPanelView(
            conversation: ConversationManager(defaults: defaults),
            harnSidebarStore: store
        )

        XCTAssertEqual(store.hitlRequests.count, 2)

        let banner = try view.panelHeader.inspect().find(LLMPanelView.HitlPendingBanner.self)
        XCTAssertNoThrow(try banner.find(text: "2"))
    }

    private func postHitlRequest(id: String, requestedAt: String, projectRoot: String) {
        let request = HitlRequestSummary(
            id: id,
            requestID: id,
            traceID: "trace-\(id)",
            kind: .approval,
            agentLabel: "BURIN Agent",
            title: "Approve \(id)",
            context: nil,
            requestedAt: ISO8601DateFormatter().date(from: requestedAt),
            reviewers: ["riley"],
            approversOnRecord: [],
            approvalQuorum: 1,
            dualControlThreshold: nil,
            dualControlTotalApprovers: nil,
            escalationRole: nil,
            rawPayload: "{}"
        )

        NotificationCenter.default.post(
            name: .hitlRequestArrived,
            object: nil,
            userInfo: [
                HitlNotificationUserInfoKey.projectRoot: projectRoot,
                HitlNotificationUserInfoKey.request: request
            ]
        )
    }
}
