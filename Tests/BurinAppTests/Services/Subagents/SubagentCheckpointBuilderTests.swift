//
//  SubagentCheckpointBuilderTests.swift
//  BurinAppTests
//

@testable import BurinApp
import BurinCore
import XCTest

final class SubagentCheckpointBuilderTests: XCTestCase {
    func testCheckpointChildrenMergeRuntimeTranscriptAndExistingHandles() {
        var trace = PipelineTrace()
        trace.recordWorkerUpdate(
            workerId: "worker-live",
            workerName: "reviewer",
            status: "running",
            script: nil,
            metadata: [
                "child_session_id": "session-live",
                "task": "review code"
            ]
        )
        trace.recordWorkerUpdate(
            workerId: "worker-closed",
            workerName: "finished",
            status: "completed",
            script: nil,
            metadata: [:]
        )
        trace.recordWorkerUpdate(
            workerId: "worker-old",
            workerName: "old",
            status: "completed",
            script: nil,
            metadata: [:]
        )

        let store = TranscriptStore()
        store.apply(.upsertSubagentSuspension(SubagentSuspensionEntry(
            handle: "worker-row",
            sessionId: "session-row",
            workerName: "planner",
            reason: "waiting for input",
            status: "suspended",
            state: .parked
        )))
        store.apply(.upsertSubagentSuspension(SubagentSuspensionEntry(
            handle: "worker-done-row",
            reason: "resumed",
            status: "completed",
            state: .resumed
        )))

        let existing = [
            SubagentHandle(
                handle: "worker-saved",
                childSessionId: "session-saved",
                status: .suspended,
                summary: "saved"
            ),
            SubagentHandle(
                handle: "worker-old",
                childSessionId: "session-old",
                status: .suspended,
                summary: "old saved"
            )
        ]

        let children = SubagentCheckpointBuilder.checkpointChildren(
            trace: trace,
            transcriptStore: store,
            existing: existing
        )

        XCTAssertEqual(children?.map(\.handle), ["worker-saved", "worker-row", "worker-live"])
        XCTAssertEqual(children?.first(where: { $0.handle == "worker-live" })?.childSessionId, "session-live")
        XCTAssertEqual(children?.first(where: { $0.handle == "worker-live" })?.status, .running)
        XCTAssertEqual(children?.first(where: { $0.handle == "worker-live" })?.summary, "reviewer: review code")
        XCTAssertEqual(children?.first(where: { $0.handle == "worker-row" })?.summary, "planner: waiting for input")
    }

    func testRuntimeHandlesUseLatestWorkerStatus() {
        var trace = PipelineTrace()
        trace.recordWorkerUpdate(
            workerId: "worker-a",
            workerName: "a",
            status: "running",
            script: nil,
            metadata: [:]
        )
        trace.recordWorkerUpdate(
            workerId: "worker-a",
            workerName: "a",
            status: "completed",
            script: nil,
            metadata: [:]
        )
        trace.recordWorkerUpdate(
            workerId: "worker-b",
            workerName: "b",
            status: "completed",
            script: nil,
            metadata: [:]
        )
        trace.recordWorkerUpdate(
            workerId: "worker-b",
            workerName: "b",
            status: "suspended",
            script: nil,
            metadata: ["session_id": "session-b"]
        )

        let runtimeHandles = SubagentCheckpointBuilder.runtimeHandles(trace: trace)

        XCTAssertEqual(runtimeHandles.map(\.handle), ["worker-b"])
        XCTAssertEqual(runtimeHandles.first?.childSessionId, "session-b")
        XCTAssertEqual(runtimeHandles.first?.status, .suspended)
    }

    func testMergePreservesChildSessionIdWhenNewerSourceOmitsIt() {
        let store = TranscriptStore()
        store.apply(.upsertSubagentSuspension(SubagentSuspensionEntry(
            handle: "worker-a",
            workerName: "reviewer",
            reason: "waiting",
            status: "suspended",
            state: .suspended
        )))

        let children = SubagentCheckpointBuilder.checkpointChildren(
            trace: nil,
            transcriptStore: store,
            existing: [
                SubagentHandle(
                    handle: "worker-a",
                    childSessionId: "session-a",
                    status: .running,
                    summary: "old"
                )
            ]
        )

        XCTAssertEqual(children?.first?.childSessionId, "session-a")
        XCTAssertEqual(children?.first?.status, .suspended)
        XCTAssertEqual(children?.first?.summary, "reviewer: waiting")
    }

    func testCheckpointChildrenReturnsNilWhenNoOpenChildrenRemain() {
        var trace = PipelineTrace()
        trace.recordWorkerUpdate(
            workerId: "worker-a",
            workerName: "a",
            status: "completed",
            script: nil,
            metadata: [:]
        )

        let children = SubagentCheckpointBuilder.checkpointChildren(
            trace: trace,
            transcriptStore: TranscriptStore(),
            existing: [
                SubagentHandle(
                    handle: "worker-a",
                    childSessionId: nil,
                    status: .suspended,
                    summary: "a"
                )
            ]
        )

        XCTAssertNil(children)
    }
}
