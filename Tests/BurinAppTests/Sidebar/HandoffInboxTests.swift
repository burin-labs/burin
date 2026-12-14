//
//  HandoffInboxTests.swift
//  BurinAppTests
//
//  Coverage for the IDE persona-handoff inbox model and local action
//  ledger used by the supervision sidebar.
//

import BurinCore
import XCTest
@testable import BurinApp

@MainActor
final class HandoffInboxTests: XCTestCase {
    func testInboxFilterShowsOnlyOpenRequestsAssignedToCurrentReviewerOrPersona() {
        let now = Date(timeIntervalSince1970: 1_000)
        let humanEvent = makeEvent(
            id: "human-1",
            target: AgentHandoffTarget(kind: "human", id: "alice", label: "Alice", uri: nil),
            createdAt: now
        )
        let personaEvent = makeEvent(
            id: "persona-1",
            target: AgentHandoffTarget(kind: "persona", id: "coder", label: "Coder", uri: nil),
            createdAt: now.addingTimeInterval(1)
        )
        let closedEvent = makeEvent(
            id: "closed-1",
            target: AgentHandoffTarget(kind: "human", id: "alice", label: "Alice", uri: nil),
            createdAt: now.addingTimeInterval(2)
        )
        let actions = [
            "closed-1": PersonaHandoffActionRecord(
                handoffID: "closed-1",
                kind: .accept,
                actor: "alice",
                createdAt: now
            )
        ]

        let visible = PersonaHandoffInboxFilter(reviewer: "alice", currentPersona: "coder", now: now)
            .visible(events: [humanEvent, personaEvent, closedEvent], latestActions: actions)

        XCTAssertEqual(visible.map(\.id), ["persona-1", "human-1"])
    }

    func testPendingRequestBecomesStaleAfterDeadlineOrCheckback() {
        let now = Date(timeIntervalSince1970: 1_000)
        let event = makeEvent(
            id: "stale-1",
            target: AgentHandoffTarget(kind: "human", id: "alice", label: "Alice", uri: nil),
            deadlineCheckback: AgentHandoffDeadlineCheckback(
                deadline: "1970-01-01T00:10:00Z",
                checkbackAt: nil
            ),
            createdAt: now
        )

        let summary = HandoffRequestSummary(event: event, latestAction: nil, evaluatedAt: now)

        XCTAssertEqual(summary.status, .stale)
    }

    func testActionStorePersistsLatestActionAndDownstreamReceipt() throws {
        let projectRoot = makeProjectRoot()
        let store = PersonaHandoffActionStore(projectRoot: projectRoot.path)
        let accepted = PersonaHandoffActionRecord(
            handoffID: "handoff-1",
            kind: .accept,
            actor: "alice",
            createdAt: Date(timeIntervalSince1970: 1_000)
        )
        let resolved = PersonaHandoffActionRecord(
            handoffID: "handoff-1",
            kind: .resolve,
            actor: "alice",
            downstreamReceipt: AgentHandoffReceiptLink(
                kind: "issue",
                label: "Issue #12",
                href: "https://github.com/example-org/example-repo/issues/12",
                status: "open"
            ),
            createdAt: Date(timeIntervalSince1970: 2_000)
        )

        try store.append(accepted)
        try store.append(resolved)

        XCTAssertEqual(store.records().count, 2)
        let latest = try XCTUnwrap(store.latestByHandoffID()["handoff-1"])
        XCTAssertEqual(latest.kind, .resolve)
        XCTAssertEqual(latest.downstreamReceipt?.label, "Issue #12")
    }

    func testRequestSummaryRedactsSecretsInVisibleFields() {
        let event = makeEvent(
            id: "secret-1",
            target: AgentHandoffTarget(kind: "human", id: "alice", label: "Alice", uri: nil),
            task: "Inspect sk-testsecret0123456789abcd",
            reason: "Token gho_testsecret0123456789abcdefghijklmnop leaked",
            evidenceRefs: [
                AgentHandoffEvidenceRef(label: "log sk-testsecret0123456789abcd")
            ],
            createdAt: Date(timeIntervalSince1970: 1_000)
        )

        let summary = HandoffRequestSummary(
            event: event,
            latestAction: nil,
            evaluatedAt: Date(timeIntervalSince1970: 1_000)
        )

        XCTAssertTrue(summary.task.contains("[redacted]"))
        XCTAssertTrue(summary.reason.contains("[redacted]"))
        XCTAssertTrue(summary.evidenceTexts.first?.contains("[redacted]") ?? false)
        XCTAssertFalse(summary.task.contains("sk-testsecret"))
        XCTAssertFalse(summary.reason.contains("gho_testsecret"))
    }

    func testWorkflowNotificationUsesStructuredSourceReceiptURL() throws {
        let event = makeEvent(
            id: "receipt-1",
            target: AgentHandoffTarget(kind: "human", id: "alice", label: "Alice", uri: nil),
            receiptLinks: [
                AgentHandoffReceiptLink(
                    kind: "run_receipt",
                    label: "Run receipt",
                    href: "https://example.com/receipt/1",
                    status: "blocked"
                )
            ],
            createdAt: Date(timeIntervalSince1970: 1_000)
        )
        let summary = HandoffRequestSummary(
            event: event,
            latestAction: nil,
            evaluatedAt: Date(timeIntervalSince1970: 1_000)
        )

        let payload = WorkflowNotificationPayload.handoff(summary)

        XCTAssertEqual(payload.kind, .handoff)
        XCTAssertEqual(payload.resourceURL, "https://example.com/receipt/1")
    }

    private func makeEvent(
        id: String,
        target: AgentHandoffTarget,
        task: String = "Review the change",
        reason: String = "Needs handoff",
        evidenceRefs: [AgentHandoffEvidenceRef] = [],
        deadlineCheckback: AgentHandoffDeadlineCheckback? = nil,
        receiptLinks: [AgentHandoffReceiptLink] = [],
        createdAt: Date
    ) -> HandoffEventEntry {
        HandoffEventEntry(
            handoff: AgentHandoffArtifact(
                id: id,
                sourcePersona: "planner",
                target: target,
                task: task,
                reason: reason,
                evidenceRefs: evidenceRefs,
                deadlineCheckback: deadlineCheckback,
                receiptLinks: receiptLinks
            ),
            createdAt: createdAt
        )
    }

    private func makeProjectRoot() -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("handoff-inbox-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
}
