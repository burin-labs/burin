//
//  DrainDecisionCardViewTests.swift
//  BurinAppTests
//

import BurinCore
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class DrainDecisionCardViewTests: XCTestCase {
    func testCardRendersDecisionAuditAndControls() throws {
        let view = DrainDecisionCardView(
            entry: makeEntry(action: .resume, signatureVerified: true),
            fixedNow: Date(timeIntervalSince1970: 1_060)
        )

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("RESUME"))
        XCTAssertTrue(texts.contains("Resume, investigate-callers"))
        XCTAssertTrue(texts.contains("suspended subagent, upstream review finished"))
        XCTAssertTrue(texts.contains("decider drain-session-1, item worker-1"))
        XCTAssertTrue(texts.contains { $0.contains("signature verified") })
        XCTAssertEqual(try view.inspect().findAll(ViewType.Button.self).count, 2)
    }

    func testOverrideButtonPostsControlIntent() throws {
        let expectation = expectation(description: "override notification")
        let token = NotificationCenter.default.addObserver(
            forName: .drainDecisionControlIntent,
            object: nil,
            queue: nil
        ) { notification in
            let intent = DrainDecisionControlIntent.from(userInfo: notification.userInfo)
            XCTAssertEqual(intent?.kind, .override)
            XCTAssertEqual(intent?.pipelineId, "pipeline-abc")
            XCTAssertEqual(intent?.itemId, "worker-1")
            XCTAssertEqual(intent?.originalAction, "resume")
            XCTAssertEqual(intent?.requestedAction, "cancel")
            expectation.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let view = DrainDecisionCardView(entry: makeEntry(action: .resume))
        let buttons = try view.inspect().findAll(ViewType.Button.self)
        try buttons[1].tap()
        wait(for: [expectation], timeout: 1)
    }

    func testUndoButtonPostsControlIntentForUndoableDecision() throws {
        let expectation = expectation(description: "undo notification")
        let token = NotificationCenter.default.addObserver(
            forName: .drainDecisionControlIntent,
            object: nil,
            queue: nil
        ) { notification in
            let intent = DrainDecisionControlIntent.from(userInfo: notification.userInfo)
            XCTAssertEqual(intent?.kind, .undo)
            XCTAssertEqual(intent?.originalAction, "cancel")
            XCTAssertNil(intent?.requestedAction)
            expectation.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let view = DrainDecisionCardView(entry: makeEntry(action: .cancel))
        let buttons = try view.inspect().findAll(ViewType.Button.self)
        XCTAssertEqual(buttons.count, 2)
        try buttons[1].tap()
        wait(for: [expectation], timeout: 1)
    }

    private func makeEntry(
        action: DrainDecisionEntry.Action,
        signatureVerified: Bool? = nil
    ) -> DrainDecisionEntry {
        DrainDecisionEntry(
            pipelineId: "pipeline-abc",
            itemCategory: .suspendedSubagent,
            itemId: "worker-1",
            itemSummary: "investigate-callers",
            action: action,
            reason: "upstream review finished",
            decidedAtTurn: 42,
            settlementAgentSessionId: "drain-session-1",
            signedAtISO: "2026-05-22T17:00:00Z",
            signature: "sig-1",
            keyId: "key-1",
            signatureVerified: signatureVerified,
            auditEventId: "audit-1",
            createdAt: Date(timeIntervalSince1970: 1_000)
        )
    }
}
