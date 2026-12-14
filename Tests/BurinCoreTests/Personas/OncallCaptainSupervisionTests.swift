import AcceptanceSupport
import Foundation
import XCTest
@testable import BurinCore

final class OncallCaptainSupervisionTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        _ = try SubprocessIntegrationTestSupport.requireHarnBinary()
    }

    func testMergeCompletionEmitsReceiptHandoffAndQueuePosition() throws {
        let report = makeReport(
            trigger: .mergeCompletion,
            followup: makeFollowup(),
            logQueryResult: nil
        )
        let projection = OncallCaptainSupervision(
            config: OncallCaptainConfig(connectorId: "render-logs"),
            projectRoot: "/tmp/burin-code",
            baseEventID: 0
        )
        let events = try projection.events(from: report)
        XCTAssertEqual(events.count, 3)

        // Event 1: merge_captain receipt
        XCTAssertEqual(events[0].persona.personaKind, "merge_captain")
        XCTAssertEqual(events[0].updateKind, .receipt)
        if case .receipt(let receipt) = events[0].payload {
            XCTAssertEqual(receipt.kind, "merge_completed")
        } else {
            XCTFail("expected receipt payload")
        }

        // Event 2: merge → oncall handoff (open)
        XCTAssertEqual(events[1].persona.personaKind, "merge_captain")
        XCTAssertEqual(events[1].updateKind, .handoff)
        if case .handoff(let handoff) = events[1].payload {
            XCTAssertEqual(handoff.status, .open)
            XCTAssertEqual(handoff.artifact.fromPersona, "merge_captain")
            XCTAssertEqual(handoff.artifact.toPersona, "oncall_captain")
            XCTAssertTrue(handoff.artifact.evidence.contains("connector:render-logs"))
        } else {
            XCTFail("expected handoff payload")
        }

        // Event 3: oncall_captain queue_position
        XCTAssertEqual(events[2].persona.personaKind, "oncall_captain")
        XCTAssertEqual(events[2].updateKind, .queuePosition)
        if case .queuePosition(let queue) = events[2].payload {
            XCTAssertEqual(queue.queueDepth, 1)
            XCTAssertEqual(queue.position, 1)
        } else {
            XCTFail("expected queue_position payload")
        }

        XCTAssertEqual(events.map(\.eventId), [1, 2, 3])
    }

    func testMergeCompletionWithoutFollowupOnlyEmitsMergeReceipt() throws {
        let report = makeReport(trigger: .mergeCompletion, followup: nil, logQueryResult: nil)
        let projection = OncallCaptainSupervision(
            config: .default,
            projectRoot: nil
        )
        let events = try projection.events(from: report)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.updateKind, .receipt)
        XCTAssertEqual(events.first?.persona.personaId, "merge_captain_default")
    }

    func testHealthyLogCheckEmitsCleanReceiptAndResolvesHandoff() throws {
        let result = PRMonitorLogQueryResult(
            connectorId: "render-logs",
            status: .healthy,
            summary: "No matches",
            matchingLines: 0,
            queriedAt: "2026-05-10T18:00:00Z"
        )
        let report = makeReport(trigger: .delayedLogCheck, followup: makeFollowup(), logQueryResult: result)
        let projection = OncallCaptainSupervision(
            config: OncallCaptainConfig(connectorId: "render-logs"),
            projectRoot: "/tmp/burin-code"
        )
        let events = try projection.events(from: report)
        XCTAssertEqual(events.count, 4, "expected running + clean receipt + succeeded + handoff resolved")

        XCTAssertEqual(events[0].updateKind, .repairWorkerStatus)
        if case .repairWorkerStatus(let payload) = events[0].payload {
            XCTAssertEqual(payload.lifecycle, .running)
        }
        XCTAssertEqual(events[1].updateKind, .receipt)
        if case .receipt(let payload) = events[1].payload {
            XCTAssertEqual(payload.kind, "log_check_clean")
        }
        XCTAssertEqual(events[2].updateKind, .repairWorkerStatus)
        if case .repairWorkerStatus(let payload) = events[2].payload {
            XCTAssertEqual(payload.lifecycle, .succeeded)
        }
        XCTAssertEqual(events[3].updateKind, .handoff)
        XCTAssertEqual(events[3].persona.personaKind, "merge_captain")
        if case .handoff(let payload) = events[3].payload {
            XCTAssertEqual(payload.status, .resolved)
        }
    }

    func testAnomalousLogCheckEmitsPendingApprovalAndEscalationHandoff() throws {
        let result = PRMonitorLogQueryResult(
            connectorId: "render-logs",
            status: .anomaliesDetected,
            summary: "4 anomalous log lines",
            matchingLines: 4,
            detail: "replay loop after deploy",
            queriedAt: "2026-05-10T18:00:00Z"
        )
        let report = makeReport(trigger: .delayedLogCheck, followup: makeFollowup(), logQueryResult: result)
        let projection = OncallCaptainSupervision(
            config: OncallCaptainConfig(
                connectorId: "render-logs",
                escalationTarget: "human:sre-rotation"
            ),
            projectRoot: nil
        )
        let events = try projection.events(from: report)
        XCTAssertEqual(events.count, 4)
        XCTAssertEqual(events[0].updateKind, .repairWorkerStatus)
        XCTAssertEqual(events[1].updateKind, .approval)
        if case .approval(let payload) = events[1].payload {
            XCTAssertEqual(payload.decision, .pending)
            XCTAssertEqual(payload.sideEffectClass, .externalAPI)
        }
        XCTAssertEqual(events[2].updateKind, .receipt)
        if case .receipt(let payload) = events[2].payload {
            XCTAssertEqual(payload.kind, "log_check_anomalies")
        }
        XCTAssertEqual(events[3].updateKind, .handoff)
        if case .handoff(let payload) = events[3].payload {
            XCTAssertEqual(payload.artifact.toPersona, "human:sre-rotation")
        }
    }

    func testConnectorUnavailableEmitsFailedLifecycleAndDLQReceipt() throws {
        let result = PRMonitorLogQueryResult(
            connectorId: "render-logs",
            status: .connectorUnavailable,
            summary: "Connector unauthorized",
            recoveryHint: "Run /connectors setup render-logs",
            queriedAt: "2026-05-10T18:00:00Z"
        )
        let report = makeReport(trigger: .delayedLogCheck, followup: makeFollowup(), logQueryResult: result)
        let projection = OncallCaptainSupervision(
            config: OncallCaptainConfig(connectorId: "render-logs"),
            projectRoot: nil
        )
        let events = try projection.events(from: report)
        // running, failed lifecycle, dlq receipt
        XCTAssertEqual(events.count, 3)
        if case .repairWorkerStatus(let payload) = events[1].payload {
            XCTAssertEqual(payload.lifecycle, .failed)
        } else {
            XCTFail("expected failed lifecycle on event 2")
        }
        if case .receipt(let payload) = events[2].payload {
            XCTAssertEqual(payload.kind, "log_check_dlq")
        } else {
            XCTFail("expected dlq receipt on event 3")
        }
    }

    func testMissingProviderProducesSameDLQShape() throws {
        let report = makeReport(trigger: .delayedLogCheck, followup: makeFollowup(), logQueryResult: nil)
        let projection = OncallCaptainSupervision(
            config: OncallCaptainConfig(connectorId: "render-logs"),
            projectRoot: nil
        )
        let events = try projection.events(from: report)
        XCTAssertEqual(events.count, 3)
        if case .receipt(let payload) = events[2].payload {
            XCTAssertEqual(payload.kind, "log_check_dlq")
        } else {
            XCTFail("expected dlq receipt when no provider attached")
        }
    }

    func testSinkAppendsEventsAcrossRuns() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("oncall-sink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mergeReport = makeReport(
            trigger: .mergeCompletion,
            followup: makeFollowup(),
            logQueryResult: nil
        )
        let firstWrite = try OncallCaptainSupervisionSink.append(
            report: mergeReport,
            projectRoot: tmp.path
        )
        XCTAssertEqual(firstWrite.count, 3)
        XCTAssertEqual(firstWrite.map(\.eventId), [1, 2, 3])

        let cleanResult = PRMonitorLogQueryResult(
            connectorId: "render-logs",
            status: .healthy,
            summary: "No matches",
            queriedAt: "2026-05-10T18:10:00Z"
        )
        let logReport = makeReport(
            trigger: .delayedLogCheck,
            followup: makeFollowup(),
            logQueryResult: cleanResult
        )
        let secondWrite = try OncallCaptainSupervisionSink.append(
            report: logReport,
            projectRoot: tmp.path
        )
        // 4 new events, IDs continuing from 4.
        XCTAssertEqual(secondWrite.count, 4)
        XCTAssertEqual(secondWrite.first?.eventId, 4)
        XCTAssertEqual(secondWrite.last?.eventId, 7)

        // Re-read the persisted ndjson to confirm the events survived across
        // runs and the last event id continues to 7.
        let url = OncallCaptainSupervisionSink.eventsURL(projectRoot: tmp.path)
        let ndjson = try String(contentsOf: url, encoding: .utf8)
        let lines = ndjson.split(separator: "\n").filter { !$0.isEmpty }
        let lastEvent = try JSONDecoder().decode(
            SupervisionEvent.self,
            from: Data(lines[lines.count - 1].utf8)
        )
        XCTAssertEqual(lastEvent.eventId, 7)
    }

    // MARK: - Factory helpers

    private func makeBundle(
        id: String = "pr-1234",
        repository: String = "example-org/example-repo",
        prNumber: Int = 1234,
        followup: PRMonitorLogQueryFollowup? = nil
    ) -> PRMonitorWorkflowBundle {
        PRMonitorWorkflowBundle(
            id: id,
            repository: repository,
            pullRequestNumber: prNumber,
            title: "Test PR",
            headRef: "octocat/test",
            baseRef: "main",
            projectRoot: "/tmp/burin-code",
            verificationCommands: ["swift test"],
            logQueryFollowup: followup,
            createdAt: "2026-05-10T18:00:00Z"
        )
    }

    private func makeSnapshot() -> PRMonitorSnapshot {
        PRMonitorSnapshot(
            pullRequestNumber: 1234,
            title: "Test PR",
            headRef: "octocat/test",
            baseRef: "main",
            isMerged: true
        )
    }

    private func makeFollowup() -> PRMonitorLogQueryFollowup {
        PRMonitorLogQueryFollowup(
            connectorId: "render-logs",
            query: "level=error",
            delaySeconds: 600,
            service: "burin-code",
            prompt: "Diagnose new errors."
        )
    }

    private func makeReport(
        trigger: PRMonitorTriggerKind,
        followup: PRMonitorLogQueryFollowup?,
        logQueryResult: PRMonitorLogQueryResult?
    ) -> PRMonitorWorkflowReport {
        let bundle = makeBundle(followup: followup)
        let snapshot = makeSnapshot()
        let receipts: [PRMonitorWorkflowReceipt]
        switch trigger {
        case .mergeCompletion:
            receipts = [PRMonitorWorkflowReceipt(
                id: "receipt-1",
                kind: "merge_completion",
                status: .success,
                summary: "PR merged",
                timestamp: "2026-05-10T18:00:00Z"
            )]
        case .delayedLogCheck:
            receipts = [PRMonitorWorkflowReceipt(
                id: "receipt-1",
                kind: "log_query_executed",
                status: .success,
                summary: "log check ran",
                timestamp: "2026-05-10T18:10:00Z"
            )]
        default:
            receipts = []
        }
        return PRMonitorWorkflowReport(
            bundle: bundle,
            snapshot: snapshot,
            status: trigger == .delayedLogCheck ? .merged : .merged,
            trigger: trigger,
            worktree: nil,
            events: [PRMonitorWorkflowEvent(
                kind: "snapshot",
                summary: "Loaded PR snapshot",
                timestamp: "2026-05-10T18:00:00Z"
            )],
            receipts: receipts,
            approvalRequests: [],
            transcriptAwakenings: [],
            commandResults: [],
            logQueryResult: logQueryResult
        )
    }
}
