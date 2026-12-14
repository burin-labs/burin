//
//  SubagentRestoreRendererTests.swift
//  BurinAppTests
//

@testable import BurinApp
import BurinCore
import XCTest
import AcceptanceSupport

@MainActor
final class SubagentRestoreRendererTests: XCTestCase {
    func testMissingRuntimeChildRendersStaleRow() {
        let manager = ConversationManager(defaults: isolatedDefaults())

        manager.restoreCheckpointedSubagents([
            SubagentHandle(
                handle: "worker-stale",
                childSessionId: "session-stale",
                status: .suspended,
                summary: "reviewer: check failing tests"
            )
        ])

        let entry = manager.transcriptStore.subagentSuspension(for: "worker-stale")
        XCTAssertEqual(entry?.state, .stale)
        XCTAssertEqual(entry?.status, "stale")
        XCTAssertEqual(entry?.reason, SubagentReconcileReason.staleProcessRestart)
        XCTAssertEqual(entry?.sessionId, "session-stale")
        XCTAssertEqual(entry?.workerName, "reviewer")
    }

    func testRuntimeChildRestoresCheckpointedRowWithRuntimeStatus() {
        let manager = ConversationManager(defaults: isolatedDefaults())
        var trace = PipelineTrace()
        trace.recordWorkerUpdate(
            workerId: "worker-live",
            workerName: "implementer",
            status: "suspended",
            script: nil,
            metadata: [
                "session_id": "session-live",
                "task": "finish issue"
            ]
        )
        manager.runtimeState.pipelineTrace = trace

        manager.restoreCheckpointedSubagents([
            SubagentHandle(
                handle: "worker-live",
                childSessionId: "session-old",
                status: .running,
                summary: "old summary"
            )
        ])

        let entry = manager.transcriptStore.subagentSuspension(for: "worker-live")
        XCTAssertEqual(entry?.state, .suspended)
        XCTAssertEqual(entry?.status, "suspended")
        XCTAssertEqual(entry?.reason, SubagentReconcileReason.restoredFromCheckpoint)
        XCTAssertEqual(entry?.sessionId, "session-live")
        XCTAssertEqual(entry?.workerName, "implementer")
    }

    func testRuntimeOnlyChildRendersDiscoveredRow() {
        let manager = ConversationManager(defaults: isolatedDefaults())
        var trace = PipelineTrace()
        trace.recordWorkerUpdate(
            workerId: "worker-discovered",
            workerName: "planner",
            status: "awaiting_input",
            script: nil,
            metadata: ["task": "ask operator"]
        )
        manager.runtimeState.pipelineTrace = trace

        manager.restoreCheckpointedSubagents(nil)

        let entry = manager.transcriptStore.subagentSuspension(for: "worker-discovered")
        XCTAssertEqual(entry?.state, .discovered)
        XCTAssertEqual(entry?.status, "awaiting_input")
        XCTAssertEqual(entry?.reason, SubagentReconcileReason.discoveredRuntimeChild)
        XCTAssertEqual(entry?.workerName, "planner")
    }

    private func isolatedDefaults() -> UserDefaults {
        let suiteName = "SubagentRestoreRendererTests-\(UUID().uuidString)"
        let defaults = TestUserDefaults.suite(suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }
}
