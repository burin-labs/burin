//
//  TranscriptReminderVisibilityTests.swift
//  BurinAppTests
//
//  Reminder visibility for the shared transcript, split from
//  TranscriptViewSnapshotTests to keep that type under the body-length limit.
//

import BurinCore
import SwiftUI
import ViewInspector
import XCTest
@testable import BurinApp

extension TranscriptViewSnapshotTests {
    /// Reminders are written for the model. The default transcript hides them;
    /// the audit density or Debug mode shows them, and a scope alert (the one
    /// reminder a person acts on) shows at every level.
    func testAgentFacingRemindersHiddenOutsideAuditOrDebug() throws {
        try withDebugModeDefault(false) { defaults in
            let store = TranscriptStore()
            store.apply(.upsertReminder(ReminderEntry(reminderID: "anchor", body: "agent-facing reminder")))
            store.apply(.upsertReminder(ReminderEntry(
                reminderID: "scope",
                body: "Path /tmp/elsewhere is outside the workspace",
                tags: ["scope_alert"]
            )))

            for density in TranscriptDensity.allCases {
                let view = makeTranscriptView(
                    prefix: "pair",
                    entries: [],
                    store: store,
                    showsWelcome: true,
                    debugModeDefaults: defaults,
                    density: density
                )
                let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }

                XCTAssertEqual(texts.contains("reminder:agent-facing reminder"), density == .full, "\(density)")
                XCTAssertTrue(texts.contains("reminder:Path /tmp/elsewhere is outside the workspace"), "\(density)")
                XCTAssertFalse(texts.contains("Show reminders"), "the per-view toggle is gone")
            }
        }
        try withDebugModeDefault(true) { defaults in
            let store = TranscriptStore()
            store.apply(.upsertReminder(ReminderEntry(reminderID: "anchor", body: "agent-facing reminder")))
            let view = makeTranscriptView(prefix: "pair", entries: [], store: store, debugModeDefaults: defaults)
            let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
            XCTAssertTrue(texts.contains("reminder:agent-facing reminder"))
        }
    }

    func testReminderChipNamesXMLBlockInsteadOfRenderingTags() throws {
        let view = ReminderChipView(reminder: ReminderEntry(
            reminderID: "anchor",
            body: "<workspace-anchor>\nprimary: /tmp/project\n</workspace-anchor>"
        ))
        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }

        XCTAssertTrue(texts.contains("primary: /tmp/project"))
        XCTAssertFalse(texts.contains { $0.contains("<workspace-anchor>") || $0.contains("</workspace-anchor>") })
        XCTAssertEqual(ReminderPresentation(body: "Keep Vec<String> as is").body, "Keep Vec<String> as is")
    }
}
