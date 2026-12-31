#if DEBUG // uses hooks that release builds leave out
import AppKit
import SwiftUI
import XCTest
@testable import BurinApp

@MainActor
final class ProjectSidebarWidthTests: XCTestCase {
    /// A page that needs more room than this pushes its own content off the edge.
    private let narrowest: CGFloat = 220

    func testEveryPageFitsTheNarrowestSidebar() throws {
        let tasks = try longTask()
        let orchestrator = longWorkflowState()
        for tab in ProjectSidebarTab.allCases {
            let hosting = NSHostingView(rootView: ProjectSidebarView(
                fileSystem: FileSystemModel(), selectedFilePath: .constant(nil), highlightedDirectoryPath: .constant(nil),
                orchestratorStore: orchestrator, proposalStore: WorkflowProposalSidebarStore(),
                taskStore: tasks, crystallizationStore: CrystallizationInboxStore(),
                sliceService: FlowSliceService(), selectedTab: .constant(tab)))
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: narrowest, height: 760),
                                  styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            for _ in 0..<4 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            hosting.layoutSubtreeIfNeeded()
            XCTAssertEqual(hosting.frame.width, narrowest, "\(tab.rawValue) needs a wider sidebar.")
            window.contentView = nil
        }
    }

    private let longName = "github-issue-comment-created-in-a-long-repository-name"

    private func longTask() throws -> BackgroundTaskStore {
        let run = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: run) }
        let child = """
        {"worker_id":"w","worker_name":"Session refresh coordinator investigator","run_id":"c","status":"completed",\
        "task":"Investigate the authentication session refresh coordinator timing out"}
        """
        try """
        {"schema":"harn.run_view.v1","schema_version":1,"run":{"run_id":"r","run_path":"\(run.path)","status":"completed",\
        "task":"Root","child_runs":[\(child)]},"metadata":{"child_run_count":1}}
        """.write(to: run, atomically: true, encoding: .utf8)
        let store = BackgroundTaskStore()
        store.restore(trace: nil, runRecordPath: run.path, projectRoot: run.deletingLastPathComponent().path)
        XCTAssertNotNil(store.selectedTask)
        return store
    }

    private func longWorkflowState() -> HarnOrchestratorSidebarStore {
        let store = HarnOrchestratorSidebarStore()
        let trigger = HarnTriggerSummary(
            id: longName, provider: "github", kind: "issue_comment.created", state: "active", version: 1,
            handlerKind: "workflow", received: 3, dispatched: 2, failed: 0, dlq: 1, inFlight: 1,
            lastReceivedMs: 1_713_556_800_000, flowControl: nil, rawJSON: "{}")
        let run = HarnDispatchRun(
            id: "run", status: "succeeded", kind: "dispatch_succeeded", triggerId: longName, eventId: longName,
            traceID: nil, runPath: nil, occurredAtMs: 1_713_556_800_000, attempt: 1, replayOfEventId: nil,
            error: nil, resultSummary: nil, rawJSON: "{}")
        let failure = HarnDlqEntry(
            id: "dlq", eventId: longName, triggerId: longName, provider: "github", kind: "issue_comment.created",
            state: "pending", error: "The workflow stopped after three attempts.", errorClass: "unknown",
            receivedAt: "2026-04-19T20:00:00Z", attemptCount: 3, payloadPretty: "{}", eventPretty: "{}",
            retryHistory: [], rawJSON: "{}")
        store.applyTestState(
            runtimeState: .running(bind: "127.0.0.1:7777"), triggers: [trigger], runs: [run],
            dlqEntries: [failure], selectedTriggerID: trigger.id, selectedRunID: run.id,
            selectedDlqEntryID: failure.id)
        return store
    }

    func testBadgeSaysWhenThereAreMoreThanItCanShow() {
        XCTAssertEqual(sidebarBadgeText(99), "99")
        XCTAssertEqual(sidebarBadgeText(100), "99+")
    }
}
#endif
