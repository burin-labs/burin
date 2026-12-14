//
//  PanelScopeAlertTests.swift
//  BurinAppTests
//
//  The side panel shows scope alerts at every transcript density, so it must
//  offer the same add-root and re-anchor actions as the full-window view.
//

import BurinCore
import SwiftUI
import ViewInspector
import XCTest
@testable import BurinApp
import AcceptanceSupport

@MainActor
final class PanelScopeAlertTests: XCTestCase {
    private let reminder = ReminderEntry(
        reminderID: "scope-1",
        body: "<scope-alert>Path /tmp/elsewhere/file.swift is outside the workspace.</scope-alert>",
        tags: ["scope_alert"]
    )

    func testPanelRendersScopeAlertAsActionBarWithoutHandoffAction() throws {
        let suiteName = "PanelScopeAlertTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestUserDefaults.suite(suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let panel = LLMPanelView(
            conversation: ConversationManager(defaults: defaults),
            harnSidebarStore: HarnOrchestratorSidebarStore()
        )

        let row = try panel.panelReminderRow(reminder).inspect()
        let bar = try row.find(ScopeAlertActionBar.self)
        let labels = bar.findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertFalse(labels.contains("Open in new window"), "the panel has no handoff plumbing")
        XCTAssertThrowsError(try row.find(ReminderChipView.self))
    }

    /// A side-chat pane holds its own conversation, which the editor shell
    /// does not mount roots for, so it shows a readable notice instead.
    func testSideChatPaneShowsNoticeWithoutActionsOrMarkup() throws {
        let suiteName = "PanelScopeAlertTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestUserDefaults.suite(suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let pane = LLMPanelView(
            conversation: ConversationManager(defaults: defaults),
            harnSidebarStore: HarnOrchestratorSidebarStore(),
            showsSideChatWorkspace: false,
            paneID: UUID()
        )

        let row = try pane.panelReminderRow(reminder).inspect()
        XCTAssertThrowsError(try row.find(ScopeAlertActionBar.self))
        let texts = row.findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains(L10n.Reminders.outsideWorkspace))
        XCTAssertFalse(texts.contains { $0.contains("<scope-alert") })
    }

    /// The shell acts only for the conversation that raised the alert, and
    /// tells that panel when the request is settled.
    func testShellRequestKeepsItsOriginAndResolutionReachesThePanel() throws {
        let origin = NSObject()
        let note = Notification(name: .addRootToWorkspace, object: origin, userInfo: [
            ScopeAlertNotificationKey.path: "/tmp/lib",
            ScopeAlertNotificationKey.reminderID: "id:scope-1"
        ])
        let request = try XCTUnwrap(ScopeAlertReminderContext.request(from: note))
        XCTAssertTrue(request.origin === origin)

        let otherPane = NSObject()
        let posted = MutexBox<Notification?>(initialState: nil)
        let observer = NotificationCenter.default.addObserver(
            forName: .scopeAlertResolved,
            object: nil,
            queue: nil
        ) { note in posted.withLock { $0 = note } }
        defer { NotificationCenter.default.removeObserver(observer) }
        ScopeAlertReminderContext.postResolved(reminderID: "id:scope-1", for: origin)
        let resolvedNote = try XCTUnwrap(posted.withLock { $0 })
        XCTAssertEqual(ScopeAlertReminderContext.resolvedReminderID(from: resolvedNote, for: origin), "id:scope-1")
        XCTAssertNil(
            ScopeAlertReminderContext.resolvedReminderID(from: resolvedNote, for: otherPane),
            "another pane must keep its own alert"
        )
    }

    func testScopeAlertCarriesItsFolderToTheEditorShell() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("PanelScopeAlertTests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("projects/app").path
        let sibling = base.appendingPathComponent("projects/lib").path
        for path in [root, sibling] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        let siblingAlert = ReminderEntry(
            reminderID: "scope-2",
            body: "<scope-alert>The agent tried to read \(sibling)/Theme.swift.</scope-alert>",
            tags: ["scope_alert"]
        )
        let context = try XCTUnwrap(
            ScopeAlertReminderContext(reminder: siblingAlert, workspace: Workspace(primaryPath: root))
        )
        let folder = try XCTUnwrap(context.suggestedRootPath)

        let origin = NSObject()
        let delivered = MutexBox<ScopeAlertRequest?>(initialState: nil)
        let observer = NotificationCenter.default.addObserver(
            forName: .addRootToWorkspace,
            object: nil,
            queue: nil
        ) { note in delivered.withLock { $0 = ScopeAlertReminderContext.request(from: note) } }
        defer { NotificationCenter.default.removeObserver(observer) }

        context.post(.addRootToWorkspace, from: origin)
        let received = delivered.withLock { $0 }

        XCTAssertEqual(received?.path, folder)
        XCTAssertEqual(received?.reminderID, siblingAlert.id)
        XCTAssertTrue(received?.origin === origin)
        XCTAssertNil(
            ScopeAlertReminderContext.request(from: Notification(name: .addRootToWorkspace)),
            "the menu command carries no folder and still opens the chooser"
        )
    }
}
