import XCTest
import BurinCore
@testable import BurinApp

@MainActor
final class HarnSessionInspectorDelegatedTasksTests: XCTestCase {
    private var tempRoot: String!
    private var projectRoot: String!

    override func setUp() async throws {
        try await super.setUp()
        tempRoot = NSTemporaryDirectory() + "burin-delegated-tasks-\(UUID().uuidString)"
        projectRoot = tempRoot + "/project"
        try? FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: projectRoot + "/.harn-runs", withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: projectRoot + "/.harn/workers", withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: projectRoot + "/.harn/worktrees/worker-a", withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: projectRoot + "/.harn/worktrees/worker-a/artifacts", withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(atPath: tempRoot)
        try await super.tearDown()
    }

    func testDelegatedTasksFromRunViewResolvesChildAndArtifacts() throws {
        let parentRunPath = projectRoot + "/.harn-runs/parent.json"
        let childRunPath = projectRoot + "/.harn-runs/child.json"

        let childView = try decodeRunView([
            "schema": "harn.run_view.v1",
            "schema_version": 1,
            "run": [
                "run_id": "child-run",
                "session_id": "session-1",
                "run_path": childRunPath,
                "status": "completed",
                "task": "Implement the parser fix",
                "started_at": "2026-04-20T12:00:00Z",
                "finished_at": "2026-04-20T12:05:00Z"
            ],
            "transcript": [
                "present": true,
                "message_count": 2,
                "event_count": 1,
                "summary": "Parser fix complete."
            ],
            "visible_text": "Parser fix complete.",
            "artifacts": [
                [
                    "id": "artifact-1",
                    "kind": "test_result",
                    "title": "Unit tests",
                    "preview": "All tests passed."
                ],
                [
                    "id": "artifact-2",
                    "kind": "diff",
                    "title": "Patch diff"
                ]
            ]
        ])

        let parentView = try decodeRunView([
            "schema": "harn.run_view.v1",
            "schema_version": 1,
            "run": [
                "run_id": "parent-run",
                "session_id": "session-1",
                "run_path": parentRunPath,
                "status": "completed",
                "task": "Delegate work",
                "started_at": "2026-04-20T11:59:00Z",
                "child_runs": [
                    [
                        "worker_id": "worker-a",
                        "worker_name": "worker-a",
                        "task": "Implement the parser fix",
                        "status": "completed",
                        "run_id": "child-run",
                        "run_path": ".harn-runs/child.json"
                    ]
                ]
            ]
        ])

        let tasks = HarnSessionInspector.delegatedTasks(
            from: parentView,
            parentRunPath: parentRunPath,
            projectRoot: projectRoot,
            childViewsByPath: [childRunPath: childView]
        )

        XCTAssertEqual(tasks.count, 1)
        let task = try XCTUnwrap(tasks.first)
        XCTAssertEqual(task.workerId, "worker-a")
        XCTAssertEqual(task.task, "Implement the parser fix")
        XCTAssertEqual(task.status, .completed)
        XCTAssertNil(task.execution)
        XCTAssertNil(task.worktreePath)
        XCTAssertEqual(task.cleanupState, .unavailable)
        XCTAssertTrue(task.hasTranscript)
        XCTAssertEqual(task.runPath, childRunPath)
        XCTAssertNil(task.snapshotPath)
        XCTAssertTrue(task.artifacts.contains(where: { $0.kind == "run_log" && $0.path == childRunPath }))
        XCTAssertTrue(task.artifacts.contains(where: { $0.title == "Unit tests" && $0.preview == "All tests passed." }))
        XCTAssertTrue(task.artifacts.contains(where: { $0.title == "Patch diff" }))
    }

    func testHistorySignatureFromRunViewUsesProjectionMetadata() throws {
        let view = try decodeRunView([
            "schema": "harn.run_view.v1",
            "schema_version": 1,
            "run": [
                "run_id": "run-1",
                "session_id": "harn-session-1"
            ],
            "projection": [
                "last_event_id": 2,
                "prefix_hash": "sha256:abc123",
                "projection_id": "projection-1",
                "projection_hash": "sha256:projection"
            ]
        ])

        let signature = HarnSessionInspector.historySignature(from: view)

        XCTAssertEqual(signature.sessionId, "harn-session-1")
        XCTAssertEqual(signature.lastEventId, "2")
        XCTAssertEqual(signature.projectionId, "projection-1")
        XCTAssertEqual(signature.projectionHash, "sha256:projection")
        XCTAssertEqual(signature.projectionPrefixHash, "sha256:abc123")
        XCTAssertEqual(signature.hasProjectionSignature, true)
    }

    private func decodeRunView(_ object: [String: Any]) throws -> HarnRunView {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted])
        return try JSONDecoder().decode(HarnRunView.self, from: data)
    }
}
