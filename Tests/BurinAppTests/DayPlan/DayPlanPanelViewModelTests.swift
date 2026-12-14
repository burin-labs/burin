//
//  DayPlanPanelViewModelTests.swift
//  BurinAppTests
//
//  Exercise the observable state on `DayPlanPanelViewModel` — reorder
//  / remove / hand-off. The SwiftUI panel itself is out of scope here;
//  the view model is pure logic and shouldn't need a UI host to test.
//

import Foundation
import XCTest

import BurinCore
@testable import BurinApp

@MainActor
final class DayPlanPanelViewModelTests: XCTestCase {

    // MARK: - Fixtures

    private var fixture: DayPlan {
        DayPlanFixture.threeRoot3Item()
    }

    private var fixtureIds: [String] {
        fixture.items.map(\.id)
    }

    // MARK: - Tests

    func testReorderMovesItemToNewIndexAndPreservesOthers() {
        let viewModel = DayPlanPanelViewModel(plan: fixture)
        let ids = fixtureIds
        XCTAssertEqual(ids.count, 3, "fixture is expected to have three items")

        // Move the first item to the end. SwiftUI's `.onMove` passes
        // `toOffset` as the post-move insertion index (length, not last
        // index) when moving forward.
        viewModel.reorder(from: IndexSet(integer: 0), to: 3)

        let updated = viewModel.plan?.items.map(\.id)
        XCTAssertEqual(updated, [ids[1], ids[2], ids[0]])
    }

    func testRemoveItemDropsItAndKeepsOtherOrdering() {
        let viewModel = DayPlanPanelViewModel(plan: fixture)
        let ids = fixtureIds

        viewModel.removeItem(id: ids[1])

        let updated = viewModel.plan?.items.map(\.id)
        XCTAssertEqual(updated, [ids[0], ids[2]])
    }

    func testRemoveItemWithUnknownIdIsNoOp() {
        let viewModel = DayPlanPanelViewModel(plan: fixture)
        let originalIds = fixtureIds

        viewModel.removeItem(id: "does-not-exist")

        XCTAssertEqual(viewModel.plan?.items.map(\.id), originalIds)
    }

    func testSetStatusUpdatesItemAndPostsUserEdit() throws {
        let isolatedCenter = NotificationCenter()
        let userEditName = Notification.Name("test.dayPlanUserDidEdit")
        let viewModel = DayPlanPanelViewModel(
            plan: fixture,
            notificationCenter: isolatedCenter,
            userEditNotification: userEditName
        )
        let owner = NSObject()
        viewModel.bind(to: owner)

        let receivedPlanData = MutexBox<Data?>(initialState: nil)
        let token = isolatedCenter.addObserver(
            forName: userEditName,
            object: nil,
            queue: nil
        ) { note in
            receivedPlanData.withLock { $0 = note.userInfo?["plan"] as? Data }
        }
        defer { isolatedCenter.removeObserver(token) }

        let id = fixture.items[0].id
        viewModel.setStatus(itemID: id, status: .completed)

        XCTAssertEqual(viewModel.plan?.items[0].status, .completed)

        let data = try XCTUnwrap(receivedPlanData.withLock { $0 })
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(DayPlan.self, from: data)
        XCTAssertEqual(decoded.items[0].status, .completed)
    }

    func testHandToAgentPostsNotificationWithEncodedMarkdownPlan() throws {
        let isolatedCenter = NotificationCenter()
        let handOffName = Notification.Name("test.handMarkdownPlanToAgent")
        let viewModel = DayPlanPanelViewModel(
            plan: fixture,
            notificationCenter: isolatedCenter,
            markdownHandOffNotification: handOffName
        )
        let owner = NSObject()
        viewModel.bind(to: owner)
        viewModel.markdownText = """
        # Edited plan

        ## Steps
        - [ ] Edited second step first
        - [ ] Original first step second
        """

        let receivedPlanData = MutexBox<Data?>(initialState: nil)
        let token = isolatedCenter.addObserver(
            forName: handOffName,
            object: nil,
            queue: nil
        ) { note in
            receivedPlanData.withLock { $0 = note.userInfo?["plan"] as? Data }
        }
        defer { isolatedCenter.removeObserver(token) }

        let success = viewModel.handToAgent()
        XCTAssertTrue(success)

        let data = try XCTUnwrap(receivedPlanData.withLock { $0 })
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(MarkdownPlanDocument.self, from: data)
        XCTAssertEqual(decoded.title, "Edited plan")
        XCTAssertTrue(decoded.bodyMarkdown.contains("Edited second step first"))
    }

    func testHandToAgentRejectsMarkdownWithoutExecutableSteps() {
        let isolatedCenter = NotificationCenter()
        let markdownHandOffName = Notification.Name("test.handMarkdownPlanToAgent.noSteps")
        let structuredHandOffName = Notification.Name("test.handDayPlanToAgent.noSteps")
        let viewModel = DayPlanPanelViewModel(
            plan: fixture,
            notificationCenter: isolatedCenter,
            handOffNotification: structuredHandOffName,
            markdownHandOffNotification: markdownHandOffName
        )
        viewModel.markdownText = "# Edited plan\n\nOnly prose."

        let fired = MutexBox(initialState: false)
        let markdownToken = isolatedCenter.addObserver(
            forName: markdownHandOffName,
            object: nil,
            queue: nil
        ) { _ in fired.withLock { $0 = true } }
        let structuredToken = isolatedCenter.addObserver(
            forName: structuredHandOffName,
            object: nil,
            queue: nil
        ) { _ in fired.withLock { $0 = true } }
        defer {
            isolatedCenter.removeObserver(markdownToken)
            isolatedCenter.removeObserver(structuredToken)
        }

        XCTAssertFalse(viewModel.handToAgent())
        XCTAssertFalse(fired.withLock { $0 })
    }

    func testHandToAgentWithoutPlanIsNoOp() {
        let isolatedCenter = NotificationCenter()
        let handOffName = Notification.Name("test.handDayPlanToAgent.noop")
        let viewModel = DayPlanPanelViewModel(
            plan: nil,
            notificationCenter: isolatedCenter,
            handOffNotification: handOffName
        )

        let fired = MutexBox(initialState: false)
        let token = isolatedCenter.addObserver(
            forName: handOffName,
            object: nil,
            queue: nil
        ) { _ in fired.withLock { $0 = true } }
        defer { isolatedCenter.removeObserver(token) }

        let success = viewModel.handToAgent()
        XCTAssertFalse(success)
        XCTAssertFalse(fired.withLock { $0 }, "no notification should fire when plan is nil")
    }

    func testMarkdownEditsPostUserEditAndPersistLocally() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("MarkdownPlanViewModel-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let isolatedCenter = NotificationCenter()
        let editName = Notification.Name("test.markdownPlanUserDidEdit")
        let viewModel = DayPlanPanelViewModel(
            plan: nil,
            projectRoot: root.path,
            notificationCenter: isolatedCenter,
            markdownUserEditNotification: editName
        )
        let owner = NSObject()
        viewModel.bind(to: owner)
        viewModel.seedMarkdownIfEmpty(with: MarkdownPlanDocument(
            id: "local-plan",
            title: "Local plan",
            bodyMarkdown: "# Local plan\n\n- [ ] First",
            richness: .broad
        ))

        let receivedPlanData = MutexBox<Data?>(initialState: nil)
        let token = isolatedCenter.addObserver(
            forName: editName,
            object: nil,
            queue: nil
        ) { note in
            receivedPlanData.withLock { $0 = note.userInfo?["plan"] as? Data }
        }
        defer { isolatedCenter.removeObserver(token) }

        viewModel.markdownText = "# Local plan\n\n- [ ] Second\n- [ ] First\n\n## Constraints\n- Use Harn."
        viewModel.markdownDidChange()

        let data = try XCTUnwrap(receivedPlanData.withLock { $0 })
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(MarkdownPlanDocument.self, from: data)
        XCTAssertEqual(MarkdownPlanParser.project(markdown: decoded.bodyMarkdown).steps.map(\.content), [
            "Second",
            "First"
        ])
        XCTAssertEqual(
            try MarkdownPlanStore(projectRoot: root).load(id: "local-plan")?.bodyMarkdown,
            decoded.bodyMarkdown
        )
    }

    func testSeedIfEmptyOnlySeedsOnce() {
        let viewModel = DayPlanPanelViewModel()
        let firstPlan = fixture
        viewModel.seedIfEmpty(with: firstPlan)
        XCTAssertEqual(viewModel.plan?.items.map(\.id), firstPlan.items.map(\.id))

        // Mutate to make the second seed visibly different. If
        // `seedIfEmpty` re-seeded, we'd revert to `firstPlan`'s shape.
        viewModel.removeItem(id: firstPlan.items[0].id)
        let secondPlan = DayPlan(
            objective: "different objective",
            items: firstPlan.items,
            generatedAt: firstPlan.generatedAt
        )
        viewModel.seedIfEmpty(with: secondPlan)

        XCTAssertEqual(viewModel.plan?.objective, firstPlan.objective)
        XCTAssertEqual(viewModel.plan?.items.count, firstPlan.items.count - 1)
    }

    func testApplyExternalPlanReplacesPanelPlan() {
        let viewModel = DayPlanPanelViewModel(plan: fixture)
        let updated = fixture.withItems([
            fixture.items[0].withStatus(.completed),
            fixture.items[1],
            fixture.items[2]
        ])

        viewModel.applyExternalPlan(updated)

        XCTAssertEqual(viewModel.plan?.items[0].status, .completed)
    }

}
