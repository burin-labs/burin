import Foundation
import XCTest
import AcceptanceSupport
@testable import BurinApp

@MainActor
final class BackgroundTaskStoreTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        NotificationManager.shared.clearAll()
    }

    func testRestoreBuildsTasksFromWorkerLineageAndChildRunArtifacts() throws {
        let projectRoot = try makeProjectRoot()
        let childRunURL = projectRoot.appendingPathComponent("child-run.json")
        let rootRunURL = projectRoot.appendingPathComponent("root-run.json")

        try writeRunView(
            to: childRunURL,
            runID: "child-1",
            status: "completed",
            task: "Patch Foo.swift",
            visibleText: "Patched Foo.swift and verified the fix.",
            transcriptSummary: "Patched Foo.swift",
            artifacts: [
                artifact(id: "artifact-1", kind: "workspace_file", title: "Foo.swift", preview: "patched file"),
                artifact(id: "artifact-2", kind: "verify", title: "swift test", preview: "All tests passed")
            ]
        )

        try writeRunView(
            to: rootRunURL,
            runID: "root-1",
            status: "completed",
            task: "Root task",
            childRuns: [
                childRun(
                    workerID: "worker-1",
                    workerName: "Fixer",
                    runID: "child-1",
                    runPath: "child-run.json",
                    status: "completed",
                    task: "Patch Foo.swift"
                )
            ]
        )

        let store = BackgroundTaskStore()
        store.restore(trace: nil, runRecordPath: rootRunURL.path, projectRoot: projectRoot.path)

        XCTAssertEqual(store.tasks.count, 1)
        XCTAssertEqual(store.selectedTaskID, "worker-1")

        let task = try XCTUnwrap(store.tasks.first)
        XCTAssertEqual(task.workerName, "Fixer")
        XCTAssertEqual(task.task, "Patch Foo.swift")
        XCTAssertEqual(task.status, .completed)
        XCTAssertEqual(task.summaryText, "Patched Foo.swift and verified the fix.")
        XCTAssertEqual(task.artifactCount, 2)
        XCTAssertTrue(task.childRunPath?.hasSuffix("child-run.json") == true)
        XCTAssertNil(task.snapshotPath)
        XCTAssertEqual(task.artifacts.count, 2)
        XCTAssertEqual(task.artifacts.first?.title, "Foo.swift")
        XCTAssertEqual(task.artifacts.first?.preview, "patched file")
        XCTAssertEqual(task.artifacts.last?.title, "swift test")
        XCTAssertEqual(task.artifacts.last?.preview, "All tests passed")
    }

    func testRestoredTaskWithNoRecordedTimeClaimsNoAgeOrDuration() throws {
        let projectRoot = try makeProjectRoot()
        let rootRunURL = projectRoot.appendingPathComponent("root-run.json")
        try writeRunView(
            to: rootRunURL, runID: "root-1", status: "completed", task: "Root task",
            childRuns: [childRun(workerID: "worker-1", workerName: "Fixer", status: "completed", task: "Patch")]
        )
        let store = BackgroundTaskStore()
        store.restore(trace: nil, runRecordPath: rootRunURL.path, projectRoot: projectRoot.path)

        let task = try XCTUnwrap(store.tasks.first)
        XCTAssertNil(task.latestTimestamp)
        XCTAssertNil(task.elapsed)
        XCTAssertFalse(task.events.isEmpty)
        XCTAssertTrue(task.events.allSatisfy { $0.timestamp == nil })
    }

    func testRestoreDoesNotEmitTerminalNotifications() throws {
        let projectRoot = try makeProjectRoot()
        let rootRunURL = projectRoot.appendingPathComponent("root-run.json")

        try writeRunView(
            to: rootRunURL,
            runID: "root-1",
            status: "failed",
            task: "Root task",
            childRuns: [
                childRun(
                    workerID: "worker-1",
                    workerName: "Verifier",
                    status: "failed",
                    task: "Run tests"
                )
            ]
        )

        let store = BackgroundTaskStore()
        store.restore(trace: nil, runRecordPath: rootRunURL.path, projectRoot: projectRoot.path)

        XCTAssertEqual(store.tasks.first?.status, .failed)
        XCTAssertTrue(NotificationManager.shared.notifications.isEmpty)
    }

    func testDayPlanLedgerItemsIncludeOnlyOpenTasksWithWorkspaceScope() throws {
        let projectRoot = try makeProjectRoot()
        let rootRunURL = projectRoot.appendingPathComponent("root-run.json")
        try writeRunView(
            to: projectRoot.appendingPathComponent("open-child.json"),
            runID: "open-child",
            status: "running",
            task: "Finish the feature slice",
            transcriptSummary: "Waiting on a local verification pass."
        )
        try writeRunView(
            to: rootRunURL,
            runID: "root-1",
            status: "running",
            task: "Root task",
            childRuns: [
                childRun(
                    workerID: "open-task",
                    workerName: "Verifier",
                    runID: "open-child",
                    runPath: "open-child.json",
                    status: "running",
                    task: "Finish the feature slice"
                ),
                childRun(workerID: "done-task", workerName: "Shipper", status: "completed", task: "Already shipped")
            ]
        )

        let store = BackgroundTaskStore()
        store.restore(trace: nil, runRecordPath: rootRunURL.path, projectRoot: projectRoot.path)

        let items = store.dayPlanLedgerItems(roots: [projectRoot.path])

        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].id, "open-task")
        XCTAssertEqual(items[0].title, "Finish the feature slice")
        XCTAssertEqual(items[0].scope, projectRoot.lastPathComponent)
        XCTAssertEqual(items[0].kind, "Verifier")
        XCTAssertEqual(items[0].summary, "Waiting on a local verification pass.")
    }

    func testCancelTaskOnRunningWorkerOptimisticallyMarksCancelledAndPostsIntent() throws {
        let projectRoot = try makeProjectRoot()
        let rootRunURL = projectRoot.appendingPathComponent("root-run.json")
        try writeRunView(
            to: rootRunURL,
            runID: "root-1",
            status: "running",
            task: "Root task",
            childRuns: [
                childRun(
                    workerID: "worker-1",
                    workerName: "RunningWorker",
                    status: "running",
                    task: "Refactor module"
                )
            ]
        )

        let store = BackgroundTaskStore()
        store.configure(projectRoot: projectRoot.path)
        store.restore(trace: nil, runRecordPath: rootRunURL.path, projectRoot: projectRoot.path)

        let initial = try XCTUnwrap(store.tasks.first)
        XCTAssertEqual(initial.status, .running)
        XCTAssertTrue(initial.canCancel)
        XCTAssertFalse(initial.isResumable)

        let intentExpectation = expectation(description: "worker control intent posted")
        let capturedIntent = LockedCapture<WorkerControlIntent>()
        let token = NotificationCenter.default.addObserver(
            forName: .workerControlIntent,
            object: nil,
            queue: nil
        ) { notification in
            if let intent = WorkerControlIntent.from(userInfo: notification.userInfo) {
                capturedIntent.set(intent)
                intentExpectation.fulfill()
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        XCTAssertNotNil(store.cancelTask(id: "worker-1", reason: "Wrong direction"))

        wait(for: [intentExpectation], timeout: 1.0)

        let updated = try XCTUnwrap(store.tasks.first)
        XCTAssertEqual(updated.status, .cancelled)
        XCTAssertTrue(updated.pendingCancel)
        XCTAssertFalse(updated.canCancel, "Cancel should not double-fire once requested")
        XCTAssertEqual(updated.directives.last?.kind, .cancel)
        XCTAssertEqual(updated.directives.last?.instruction, "Wrong direction")
        XCTAssertEqual(capturedIntent.value?.kind, .cancel)
        XCTAssertEqual(capturedIntent.value?.workerId, "worker-1")

        let markerPath = projectRoot
            .appendingPathComponent(".burin/worker-directives/worker-1.cancel")
            .path
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerPath))
    }

    func testCancelTaskRefusedForTerminalWorkers() throws {
        let projectRoot = try makeProjectRoot()
        let rootRunURL = projectRoot.appendingPathComponent("root-run.json")
        try writeRunView(
            to: rootRunURL,
            runID: "root-1",
            status: "completed",
            task: "Root task",
            childRuns: [
                childRun(
                    workerID: "worker-1",
                    workerName: "DoneWorker",
                    status: "completed",
                    task: "Already finished"
                )
            ]
        )

        let store = BackgroundTaskStore()
        store.configure(projectRoot: projectRoot.path)
        store.restore(trace: nil, runRecordPath: rootRunURL.path, projectRoot: projectRoot.path)

        XCTAssertNil(store.cancelTask(id: "worker-1"))
    }

    func testRequestContinueRecordsDirectiveAndPostsIntent() throws {
        let projectRoot = try makeProjectRoot()
        let childRunURL = projectRoot.appendingPathComponent("child-run.json")
        let rootRunURL = projectRoot.appendingPathComponent("root-run.json")
        try writeRunView(
            to: childRunURL,
            runID: "child-1",
            status: "completed",
            task: "Original task",
            visibleText: "Done.",
            transcriptSummary: "Done"
        )
        try writeRunView(
            to: rootRunURL,
            runID: "root-1",
            status: "completed",
            task: "Root task",
            childRuns: [
                childRun(
                    workerID: "worker-1",
                    workerName: "DoneWorker",
                    runID: "child-1",
                    runPath: "child-run.json",
                    status: "completed",
                    task: "Original task"
                )
            ]
        )

        let store = BackgroundTaskStore()
        store.configure(projectRoot: projectRoot.path)
        store.restore(trace: nil, runRecordPath: rootRunURL.path, projectRoot: projectRoot.path)

        let task = try XCTUnwrap(store.tasks.first)
        XCTAssertTrue(task.isResumable)

        let intentExpectation = expectation(description: "continue intent posted")
        let capturedIntent = LockedCapture<WorkerControlIntent>()
        let token = NotificationCenter.default.addObserver(
            forName: .workerControlIntent,
            object: nil,
            queue: nil
        ) { notification in
            if let intent = WorkerControlIntent.from(userInfo: notification.userInfo) {
                capturedIntent.set(intent)
                intentExpectation.fulfill()
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let directive = store.requestContinue(id: "worker-1", instruction: "Now also rename it")
        XCTAssertNotNil(directive)

        wait(for: [intentExpectation], timeout: 1.0)

        XCTAssertEqual(capturedIntent.value?.kind, .continue)
        XCTAssertEqual(capturedIntent.value?.instruction, "Now also rename it")
        XCTAssertEqual(store.directives(for: "worker-1").map(\.kind), [.continue])
    }

    func testRequestContinueRefusedForNonResumableWorkers() throws {
        let projectRoot = try makeProjectRoot()
        let rootRunURL = projectRoot.appendingPathComponent("root-run.json")
        try writeRunView(
            to: rootRunURL,
            runID: "root-1",
            status: "running",
            task: "Root task",
            childRuns: [
                childRun(
                    workerID: "worker-1",
                    workerName: "Running",
                    status: "running",
                    task: "Still going"
                )
            ]
        )

        let store = BackgroundTaskStore()
        store.configure(projectRoot: projectRoot.path)
        store.restore(trace: nil, runRecordPath: rootRunURL.path, projectRoot: projectRoot.path)

        XCTAssertNil(store.requestContinue(id: "worker-1", instruction: "Try this"))
        XCTAssertNil(store.requestContinue(id: "worker-1", instruction: "   "))
    }

    func testRequestRetaskDirectiveAndIntent() throws {
        let projectRoot = try makeProjectRoot()
        let childRunURL = projectRoot.appendingPathComponent("child-run.json")
        let rootRunURL = projectRoot.appendingPathComponent("root-run.json")
        try writeRunView(
            to: childRunURL,
            runID: "child-1",
            status: "completed",
            task: "Patch Foo",
            visibleText: "Patched",
            transcriptSummary: "Patched"
        )
        try writeRunView(
            to: rootRunURL,
            runID: "root-1",
            status: "completed",
            task: "Root task",
            childRuns: [
                childRun(
                    workerID: "worker-1",
                    workerName: "Patcher",
                    runID: "child-1",
                    runPath: "child-run.json",
                    status: "completed",
                    task: "Patch Foo"
                )
            ]
        )

        let store = BackgroundTaskStore()
        store.configure(projectRoot: projectRoot.path)
        store.restore(trace: nil, runRecordPath: rootRunURL.path, projectRoot: projectRoot.path)

        let intentExpectation = expectation(description: "retask intent posted")
        let token = NotificationCenter.default.addObserver(
            forName: .workerControlIntent,
            object: nil,
            queue: nil
        ) { notification in
            if let intent = WorkerControlIntent.from(userInfo: notification.userInfo),
               intent.kind == .retask {
                intentExpectation.fulfill()
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        XCTAssertNotNil(store.requestRetask(id: "worker-1", instruction: "Now write a doc page about it"))
        wait(for: [intentExpectation], timeout: 1.0)
        XCTAssertEqual(store.directives(for: "worker-1").map(\.kind), [.retask])
    }

    func testDirectiveHistoryRehydratedAfterRestore() throws {
        let projectRoot = try makeProjectRoot()
        let rootRunURL = projectRoot.appendingPathComponent("root-run.json")
        try writeRunView(
            to: rootRunURL,
            runID: "root-1",
            status: "completed",
            task: "Root task",
            childRuns: [
                childRun(
                    workerID: "worker-1",
                    workerName: "DoneWorker",
                    runID: "child-1",
                    runPath: "child-run.json",
                    status: "completed",
                    task: "Original"
                )
            ]
        )
        let childRunURL = projectRoot.appendingPathComponent("child-run.json")
        try writeRunView(
            to: childRunURL,
            runID: "child-1",
            status: "completed",
            task: "Original",
            visibleText: "Done",
            transcriptSummary: "Done"
        )

        let store = BackgroundTaskStore()
        store.configure(projectRoot: projectRoot.path)
        store.restore(trace: nil, runRecordPath: rootRunURL.path, projectRoot: projectRoot.path)
        XCTAssertNotNil(store.requestContinue(id: "worker-1", instruction: "Take 2"))

        // New store instance should pick up the persisted directive history.
        let reopened = BackgroundTaskStore()
        reopened.configure(projectRoot: projectRoot.path)
        reopened.restore(trace: nil, runRecordPath: rootRunURL.path, projectRoot: projectRoot.path)

        let task = try XCTUnwrap(reopened.tasks.first)
        XCTAssertEqual(task.directives.map(\.kind), [.continue])
        XCTAssertEqual(task.directives.first?.instruction, "Take 2")
    }
}

private func writeRunView(
    to url: URL,
    runID: String,
    status: String,
    task: String,
    visibleText: String? = nil,
    transcriptSummary: String? = nil,
    childRuns: [[String: Any]] = [],
    artifacts: [[String: Any]] = []
) throws {
    var run: [String: Any] = [
        "run_id": runID,
        "status": status,
        "task": task,
        "child_runs": childRuns,
        "run_path": url.path
    ]
    if visibleText != nil {
        run["finished_at"] = "2026-04-20T12:05:00Z"
    }

    var transcript: [String: Any] = [
        "present": transcriptSummary != nil || visibleText != nil,
        "message_count": transcriptSummary == nil && visibleText == nil ? 0 : 2,
        "event_count": transcriptSummary == nil && visibleText == nil ? 0 : 1
    ]
    if let transcriptSummary {
        transcript["summary"] = transcriptSummary
    }

    var object: [String: Any] = [
        "schema": "harn.run_view.v1",
        "schema_version": 1,
        "run": run,
        "transcript": transcript,
        "artifacts": artifacts,
        "metadata": [
            "artifact_count": artifacts.count,
            "child_run_count": childRuns.count
        ]
    ]
    if let visibleText {
        object["visible_text"] = visibleText
    }

    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    try data.write(to: url)
}

private func childRun(
    workerID: String,
    workerName: String,
    runID: String? = nil,
    runPath: String? = nil,
    status: String,
    task: String
) -> [String: Any] {
    var object: [String: Any] = [
        "worker_id": workerID,
        "worker_name": workerName,
        "status": status,
        "task": task
    ]
    if let runID {
        object["run_id"] = runID
    }
    if let runPath {
        object["run_path"] = runPath
    }
    return object
}

private func artifact(
    id: String,
    kind: String,
    title: String,
    preview: String
) -> [String: Any] {
    [
        "id": id,
        "kind": kind,
        "title": title,
        "preview": preview
    ]
}

private extension BackgroundTaskStoreTests {
    func makeProjectRoot() throws -> URL {
        try makeTemporaryDirectory(prefix: "BackgroundTaskStoreTests")
    }
}

private final class LockedCapture<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value?

    var value: Value? {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func set(_ value: Value) {
        lock.lock()
        storage = value
        lock.unlock()
    }
}
