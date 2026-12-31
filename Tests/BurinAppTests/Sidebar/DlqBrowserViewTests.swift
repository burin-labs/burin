//
//  DlqBrowserViewTests.swift
//  BurinAppTests
//
//  Surface-level coverage for the DLQ browser. These assertions look for
//  the visible labels on a fully populated state (summary card, filter
//  chips, entry rows, detail pane buttons) so future regressions break the
//  test rather than silently regressing the UI.
//

#if DEBUG // uses applyTestState, which release builds leave out
import Foundation
import SwiftUI
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class DlqBrowserViewTests: XCTestCase {
    func testRendersSummaryCardFilterAndDetailForPopulatedDlq() throws {
        let store = HarnOrchestratorSidebarStore()
        store.applyTestState(
            runtimeState: .running(bind: "127.0.0.1:9999"),
            dlqEntries: [
                makeEntry(id: "dlq_a", errorClass: "provider_5xx"),
                makeEntry(id: "dlq_b", errorClass: "handler_timeout")
            ],
            selectedDlqEntryID: "dlq_a"
        )

        let view = HarnSidebarSectionView(store: store, proposalStore: WorkflowProposalSidebarStore(), section: .dlq)
        let labels = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }

        XCTAssertTrue(labels.contains("Failures by error class"))
        XCTAssertTrue(labels.contains("2 total"))
        XCTAssertTrue(labels.contains(where: { $0.contains("Provider 5xx") }))
        XCTAssertTrue(labels.contains(where: { $0.contains("Handler timeout") }))
        // Filter chips
        XCTAssertTrue(labels.contains("Trigger"))
        XCTAssertTrue(labels.contains("Provider"))
        XCTAssertTrue(labels.contains("Class"))
        // Detail pane action buttons
        let buttons = try view.inspect().findAll(ViewType.Button.self).compactMap { try? $0.labelView().text().string() }
        XCTAssertTrue(buttons.contains("Replay event"))
        XCTAssertTrue(buttons.contains("Replay accepting drift"))
        XCTAssertTrue(buttons.contains("Export as fixture"))
        XCTAssertTrue(buttons.contains("Drop from DLQ"))
    }

    func testEmptyStateShownWhenNoEntries() throws {
        let store = HarnOrchestratorSidebarStore()
        store.applyTestState(runtimeState: .running(bind: "127.0.0.1:9999"))
        let view = HarnSidebarSectionView(store: store, proposalStore: WorkflowProposalSidebarStore(), section: .dlq)
        let labels = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }

        XCTAssertTrue(labels.contains("No DLQ entries"))
        // The summary card is only meaningful when there are entries; it
        // should still render its header but show an empty placeholder.
        XCTAssertTrue(labels.contains("No DLQ entries to summarize."))
    }

    func testFilteredEmptyStateAfterClassFilterWithoutMatches() throws {
        let store = HarnOrchestratorSidebarStore()
        store.applyTestState(
            runtimeState: .running(bind: "127.0.0.1:9999"),
            dlqEntries: [makeEntry(id: "dlq_a", errorClass: "provider_5xx")]
        )
        store.dlqFilterErrorClass = "auth_failed"

        let view = HarnSidebarSectionView(store: store, proposalStore: WorkflowProposalSidebarStore(), section: .dlq)
        let labels = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(labels.contains("No matching DLQ entries"))
    }

    private func makeEntry(id: String, errorClass: String) -> HarnDlqEntry {
        HarnDlqEntry(
            id: id,
            eventId: "evt_\(id)",
            triggerId: "alpha",
            provider: "github",
            kind: "github.issue",
            state: "pending",
            error: "boom",
            errorClass: errorClass,
            receivedAt: "2026-04-19T20:00:00Z",
            attemptCount: 1,
            payloadPretty: "{}",
            eventPretty: "{}",
            retryHistory: [],
            rawJSON: "{}"
        )
    }
}
#endif
