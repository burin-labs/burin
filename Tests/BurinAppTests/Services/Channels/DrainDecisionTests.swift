//
//  DrainDecisionTests.swift
//  BurinAppTests
//
//  Codable round-trip + JSON wire-shape pin for the `drain_decision`
//  transcript event (#960). Both sides must agree byte-for-byte with
//  `harn-vm/src/llm/helpers/transcript.rs::DrainDecision` — the
//  Harn-vm side is the source of truth; this Swift side decodes what
//  it produces.
//

@testable import BurinCore
import XCTest

final class DrainDecisionTests: XCTestCase {
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
    private let decoder = JSONDecoder()

    // MARK: - Round-trip

    func testDrainDecisionRoundTripsThroughCodable() throws {
        let decision = DrainDecision(
            pipelineId: "pipeline-abc",
            item: DrainDecisionItem(
                category: .suspendedSubagent,
                id: "wkr_a1f3",
                summary: "investigate-callers, suspended 12m ago"
            ),
            action: .resume,
            reason: "Original review is now complete on PR #123",
            decidedAtTurn: 42,
            settlementAgentSessionId: "sess_drain_001",
            signedAt: DrainDecisionSignedTimestamp(
                value: "2026-05-22T17:00:00Z",
                signature: "sig-1",
                keyId: "key-1",
                signatureVerified: true
            ),
            auditEventId: "audit-1"
        )
        let data = try encoder.encode(decision)
        let roundtripped = try decoder.decode(DrainDecision.self, from: data)
        XCTAssertEqual(roundtripped, decision)
    }

    func testDrainDecisionUsesSnakeCaseWireKeys() throws {
        let decision = DrainDecision(
            pipelineId: "p1",
            item: DrainDecisionItem(category: .queuedTrigger, id: "t1", summary: "s"),
            action: .deferItem,
            reason: "r",
            decidedAtTurn: 1,
            settlementAgentSessionId: "s1"
        )
        let data = try encoder.encode(decision)
        let json = String(bytes: data, encoding: .utf8)!
        XCTAssertTrue(json.contains("\"pipeline_id\""), "pipeline_id wire key")
        XCTAssertTrue(json.contains("\"decided_at_turn\""), "decided_at_turn wire key")
        XCTAssertTrue(json.contains("\"settlement_agent_session_id\""), "settlement_agent_session_id wire key")
        XCTAssertTrue(json.contains("\"defer\""), "deferItem Swift case encodes back as the wire raw 'defer'")
    }

    // MARK: - Enum mapping

    func testActionEnumMatchesHarnVMSerdeRawValues() {
        XCTAssertEqual(DrainDecisionAction.resume.rawValue, "resume")
        XCTAssertEqual(DrainDecisionAction.cancel.rawValue, "cancel")
        XCTAssertEqual(DrainDecisionAction.handoff.rawValue, "handoff")
        XCTAssertEqual(DrainDecisionAction.acknowledge.rawValue, "acknowledge")
        XCTAssertEqual(DrainDecisionAction.deferItem.rawValue, "defer")
        XCTAssertEqual(DrainDecisionAction.wait.rawValue, "wait")
        XCTAssertEqual(DrainDecisionAction.drain.rawValue, "drain")
        XCTAssertEqual(DrainDecisionAction.finalize.rawValue, "finalize")
    }

    func testItemCategoryEnumMatchesHarnVMSerdeRawValues() {
        XCTAssertEqual(DrainDecisionItemCategory.suspendedSubagent.rawValue, "suspended_subagent")
        XCTAssertEqual(DrainDecisionItemCategory.queuedTrigger.rawValue, "queued_trigger")
        XCTAssertEqual(DrainDecisionItemCategory.partialHandoff.rawValue, "partial_handoff")
        XCTAssertEqual(DrainDecisionItemCategory.inFlightLlmCall.rawValue, "in_flight_llm_call")
        XCTAssertEqual(DrainDecisionItemCategory.poolPendingTask.rawValue, "pool_pending_task")
    }

    // MARK: - Forward / cross-version decode

    func testDecodesHandWrittenPayloadFromTheIssueBody() throws {
        let jsonString = """
        {
          "pipeline_id": "pipeline-abc",
          "item": {
            "category": "suspended_subagent",
            "id": "wkr_a1f3",
            "summary": "investigate-callers, suspended 12m ago"
          },
          "action": "resume",
          "reason": "Original review is now complete on PR #123; resuming with the merge commit.",
          "decided_at_turn": 18,
          "settlement_agent_session_id": "drain-agent[pipeline-abc]"
        }
        """
        let json = Data(jsonString.utf8)
        let decoded = try decoder.decode(DrainDecision.self, from: json)
        XCTAssertEqual(decoded.pipelineId, "pipeline-abc")
        XCTAssertEqual(decoded.action, .resume)
        XCTAssertEqual(decoded.item.category, .suspendedSubagent)
        XCTAssertEqual(decoded.item.id, "wkr_a1f3")
    }

    func testUnknownActionFailsLoudlyForNow() {
        // We intentionally use a strict enum here (no .unknown(raw)
        // catch-all) for the action field — the inspector's
        // Override / Undo affordances need typed action handling, so
        // a new action variant in harn-vm needs a paired update on
        // the burin-code side. Fail loudly so we notice.
        let jsonString = """
        {
          "pipeline_id": "p1",
          "item": {"category": "queued_trigger", "id": "t1", "summary": "s"},
          "action": "newvariant",
          "reason": "r",
          "decided_at_turn": 1,
          "settlement_agent_session_id": "s1"
        }
        """
        let json = Data(jsonString.utf8)
        XCTAssertThrowsError(try decoder.decode(DrainDecision.self, from: json))
    }

    func testDecodesAuditSignedAtAliases() throws {
        let jsonString = """
        {
          "pipeline_id": "p1",
          "item": {"category": "pool_pending_task", "id": "pool-1", "summary": "pending task"},
          "action": "drain",
          "reason": "still settling",
          "decided_at_turn": 3,
          "settlement_agent_session_id": "s1",
          "signed_at": {
            "at": "2026-05-22T17:00:00Z",
            "signature": "sig",
            "key_id": "key",
            "signature_verified": true
          },
          "audit_event_id": "evt-1"
        }
        """
        let json = Data(jsonString.utf8)
        let decoded = try decoder.decode(DrainDecision.self, from: json)
        XCTAssertEqual(decoded.item.category, .poolPendingTask)
        XCTAssertEqual(decoded.action, .drain)
        XCTAssertEqual(decoded.signedAt?.value, "2026-05-22T17:00:00Z")
        XCTAssertEqual(decoded.signedAt?.signature, "sig")
        XCTAssertEqual(decoded.signedAt?.keyId, "key")
        XCTAssertEqual(decoded.signedAt?.signatureVerified, true)
        XCTAssertEqual(decoded.auditEventId, "evt-1")
    }
}
