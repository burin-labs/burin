#if DEBUG // uses hooks that release builds leave out
import AcceptanceSupport
import AppKit
import SwiftUI
import ViewInspector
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
                fileSystem: FileSystemModel(), selection: SelectedFile(), highlightedDirectoryPath: .constant(nil),
                orchestratorStore: orchestrator, proposalStore: WorkflowProposalSidebarStore(),
                taskStore: tasks, crystallizationStore: CrystallizationInboxStore(),
                sliceService: FlowSliceService(), selectedTab: .constant(tab)))
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: narrowest, height: 760),
                                  styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            TestWait.steady("the \(tab.rawValue) page's size") {
                hosting.layoutSubtreeIfNeeded()
                return [hosting.frame.size, hosting.fittingSize]
            }
            XCTAssertEqual(hosting.frame.width, narrowest, "\(tab.rawValue) needs a wider sidebar.")
            window.contentView = nil
        }
    }

    /// This task is finished and kept no transcript, so nothing can be done with it.
    func testATaskOffersNoControlsItCannotUse() throws {
        let tasks = try longTask()
        let task = try XCTUnwrap(tasks.selectedTask)
        XCTAssertFalse(task.canCancel || task.isResumable)
        let texts = try BackgroundTaskSidebarView(store: tasks).inspect()
            .findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains(task.workerName))
        for label in ["Controls", "Cancel", "Continue\u{2026}", "Retask\u{2026}"] {
            XCTAssertFalse(texts.contains(label), label)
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

    /// The system highlight ignores the theme, so the row draws its own.
    func testSelectedRowsKeepTheThemesColourWhenTheSelectionMoves() throws {
        let store = longWorkflowState()
        var second = try XCTUnwrap(store.runs.first)
        second = HarnDispatchRun(
            id: "second", status: second.status, kind: second.kind, triggerId: "second", eventId: "second",
            traceID: nil, runPath: nil, occurredAtMs: nil, attempt: nil, replayOfEventId: nil, error: nil,
            resultSummary: nil, rawJSON: "{}")
        store.applyTestState(
            runtimeState: .running(bind: "127.0.0.1:7777"), runs: store.runs + [second], selectedRunID: "run")
        let hosting = NSHostingView(rootView: HarnSidebarSectionView(
            store: store, proposalStore: WorkflowProposalSidebarStore(), section: .runs))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 320, height: 760),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        TestWait.until("the first run selected in the list") { firstTable(in: hosting)?.selectedRow == 0 }
        let table = try XCTUnwrap(firstTable(in: hosting))
        XCTAssertEqual(table.selectionHighlightStyle, .none)

        table.selectRowIndexes([1], byExtendingSelection: false)
        TestWait.until("the second run selected", lastSeen: store.selectedRunID ?? "none") {
            store.selectedRunID == "second"
        }
        XCTAssertEqual(table.selectionHighlightStyle, .none)
    }

    func testAListIsAsTallAsItsRowsUntilThePersonDragsTheDivider() throws {
        // Saved settings are shared by every test process running now, so the page is this one's own.
        let page = "test-\(ProcessInfo.processInfo.processIdentifier)"
        let key = SidebarListDetail<EmptyView, EmptyView>.heightKey(page)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let rows = ListRows()
        func show(_ count: Int) { rows.count = count }
        let hosting: NSView = NSHostingView(rootView: ListPage(name: page, rows: rows))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 800),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.contentView = nil }
        func height() throws -> CGFloat {
            for _ in 0..<3 { settle() }
            return try XCTUnwrap(firstTable(in: hosting)?.enclosingScrollView).frame.height
        }

        let two = try height()
        let table = try XCTUnwrap(firstTable(in: hosting))
        XCTAssertGreaterThanOrEqual(two, table.rect(ofRow: 1).maxY, "A row is cut off.")
        XCTAssertLessThan(two, table.rect(ofRow: 1).maxY + 40, "The list has empty space below its rows.")
        show(4)
        let four = try height()
        XCTAssertGreaterThan(four, two)
        show(60)
        let many = try height()
        XCTAssertGreaterThan(many, four)
        XCTAssertLessThanOrEqual(many, 400)

        UserDefaults.standard.set(210.0, forKey: key)
        XCTAssertEqual(try height(), 210, accuracy: 1)
        show(2)
        XCTAssertEqual(try height(), 210, accuracy: 1, "New rows moved the divider the person placed.")
    }

    private func settle() {
        for _ in 0..<4 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    private func firstTable(in view: NSView) -> NSTableView? {
        (view as? NSTableView) ?? view.subviews.lazy.compactMap(firstTable).first
    }

    func testOnlyAResultWrittenForAPersonIsShownAsText() throws {
        func notification(_ result: String) throws -> WorkflowNotificationPayload {
            let runs = try HarnOrchestratorSidebarStore.parseJSONInspectOutput("""
            {"bindings":[],"activations":[],"recent_dispatches":[{"kind":"dispatch_succeeded","status":"succeeded",\
            "trigger_id":"t","event_id":"e","result":\(result)}]}
            """).runs
            return try XCTUnwrap(WorkflowNotificationPayload.run(XCTUnwrap(runs.first)))
        }
        let data = try notification(#"{"ok":true}"#)
        XCTAssertNil(data.detail)
        XCTAssertEqual(data.rawResult, "{\n  \"ok\" : true\n}")
        let written = try notification(#"{"ok":true,"summary":"Closed 3 stale issues."}"#)
        XCTAssertEqual(written.detail, "Closed 3 stale issues.")
        XCTAssertNotNil(written.rawResult)
    }

    func testBadgeSaysWhenThereAreMoreThanItCanShow() {
        XCTAssertEqual(sidebarBadgeText(99), "99")
        XCTAssertEqual(sidebarBadgeText(100), "99+")
    }
}

private final class ListRows: ObservableObject {
    @Published var count = 2
}

private struct ListPage: View {
    let name: String
    @ObservedObject var rows: ListRows
    var body: some View {
        SidebarListDetail(page: name) {
            List(0..<rows.count, id: \.self) { Text(verbatim: "Run \($0)") }
        } detail: {
            Color.clear
        }
    }
}
#endif
