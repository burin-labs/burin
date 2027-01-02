import LSPClient
import SwiftUI
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class DebugThreadTreeSnapshotTests: XCTestCase {
    func testPresenterBuildsSubagentForest() {
        let roots = HarnDebugThreadPresenter.forest(from: [
            DAPThread(id: 1, name: "Main session"),
            DAPThread(id: 100, name: "research-agent", status: "running"),
            DAPThread(
                id: 101,
                name: "investigate-callers",
                parentId: 100,
                status: "suspended",
                suspendReason: "waiting on review"
            ),
            DAPThread(
                id: 102,
                name: "drain[pipeline-abc]",
                parentId: 100,
                status: "running"
            )
        ])

        XCTAssertEqual(roots.map { $0.thread.name }, ["Main session", "research-agent"])
        XCTAssertEqual(roots[1].children.map { $0.thread.name }, ["investigate-callers", "drain[pipeline-abc]"])
    }

    func testPresenterFormatsHarnLifecycleControlsAndAge() {
        let suspended = DAPThread(
            id: 101,
            name: "investigate-callers",
            parentId: 100,
            status: "suspended",
            suspendReason: "waiting on review"
        )

        XCTAssertEqual(
            HarnDebugThreadPresenter.controlHelp(
                for: .continueExecution,
                selectedThread: suspended,
                fallback: "Continue"
            ),
            "Resume with no input"
        )
        XCTAssertEqual(
            HarnDebugThreadPresenter.controlHelp(for: .stepIn, selectedThread: suspended, fallback: "Step in"),
            "Resume one turn, then pause again"
        )
        XCTAssertEqual(
            HarnDebugThreadPresenter.controlHelp(for: .stepOut, selectedThread: suspended, fallback: "Step out"),
            "Cancel this subagent"
        )
        XCTAssertEqual(
            HarnDebugThreadPresenter.ageText(
                since: Date(timeIntervalSince1970: 1_000),
                now: Date(timeIntervalSince1970: 1_120)
            ),
            "2m ago"
        )
    }

    func testSidebarRendersThreadTreeWithStatusPillsAndDrainRow() throws {
        let manager = DebugManager()
        manager.isDebugging = true
        manager.selectedThreadId = 101
        manager.threads = [
            DAPThread(id: 1, name: "Main session"),
            DAPThread(id: 100, name: "research-agent", status: "running"),
            DAPThread(
                id: 101,
                name: "investigate-callers",
                parentId: 100,
                status: "suspended",
                suspendReason: "waiting on review"
            ),
            DAPThread(
                id: 102,
                name: "drain[pipeline-abc]",
                parentId: 100,
                status: "running"
            )
        ]
        manager.threadEventDates[101] = Date(timeIntervalSinceNow: -120)

        XCTAssertTrue(manager.canInspectSelectedThread)

        let view = DebugSidebarView(
            debugManager: manager,
            runs: TestbenchReplayStore(),
            fileSystem: FileSystemModel(),
            selectedFilePath: .constant(nil)
        )

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertFalse(texts.contains("Not paused"), "Got: \(texts)")
        XCTAssertTrue(texts.contains("Threads"), "Got: \(texts)")
        XCTAssertTrue(texts.contains("research-agent"), "Got: \(texts)")
        XCTAssertTrue(texts.contains("RUNNING"), "Got: \(texts)")
        XCTAssertTrue(texts.contains("investigate-callers"), "Got: \(texts)")
        XCTAssertTrue(texts.contains("SUSPENDED"), "Got: \(texts)")
        XCTAssertTrue(texts.contains(where: { $0.contains("waiting on review") }), "Got: \(texts)")
        XCTAssertTrue(texts.contains("drain[pipeline-abc]"), "Got: \(texts)")
    }
}
