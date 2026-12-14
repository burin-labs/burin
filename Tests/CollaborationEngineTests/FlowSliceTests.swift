import XCTest
@testable import CollaborationEngine

final class FlowSliceTests: XCTestCase {

    func testProposalRoundTripsThroughSnakeCaseJSON() throws {
        let json = makeProposalJSON()
        let decoder = JSONDecoder()
        let proposal = try decoder.decode(FlowSliceProposal.self, from: Data(json.utf8))
        assertProposalFields(proposal)

        let encoded = try JSONEncoder().encode(proposal)
        let reDecoded = try decoder.decode(FlowSliceProposal.self, from: encoded)
        XCTAssertEqual(proposal, reDecoded)
    }

    private func makeProposalJSON() -> String {
        """
        {
          "id": "slice_abc",
          "intent_id": "intent_xyz",
          "project_root": "/Users/k/projects/demo",
          "title": "Tighten retry budget on the order ingestor",
          "summary": "Cap retries at 3 and surface dropped messages to the dlq stream.",
          "state": "under_review",
          "captain": { "principal": "captain@harn-flow", "persona": "ship-captain-v0", "agent_run_id": "run-77" },
          "atoms": [\(proposalAtomJSON())],
          "invariants": [\(proposalInvariantJSON())],
          "required_tests": [
            { "id": "t-1", "name": "tests/test_order_ingestor.py::test_retry_cap", "status": "passed", "duration_ms": 124 }
          ],
          "approval_chain": [
            {
              "id": "appr-1", "principal": "captain@harn-flow", "persona": "ship-captain-v0",
              "role": "captain", "decision": "pending", "comment": null, "timestamp": "2026-04-27T12:00:00.000Z"
            }
          ],
          "receipts": [
            {
              "id": "receipt-1", "kind": "gate", "label": "py-types",
              "status": "pass", "summary": "mypy --strict OK", "detail_url": null, "timestamp": "2026-04-27T12:00:01.000Z"
            }
          ],
          "created_at": "2026-04-27T12:00:00.000Z",
          "updated_at": "2026-04-27T12:00:01.000Z"
        }
        """
    }

    private func proposalAtomJSON() -> String {
        """

            {
              "atom_id": "0011223344556677889900aabbccddeeff112233445566778899aabbccddeeff",
              "sequence": 0,
              "display_path": "src/order_ingestor.py",
              "summary": "Cap retries to 3.",
              "principal": "riley",
              "persona": "agent-author",
              "agent_run_id": "run-77",
              "tool_call_id": "tc-12",
              "trace_id": "trace-901",
              "transcript_ref": "transcript:session-77/turn-3",
              "timestamp": "2026-04-27T12:00:00.000Z",
              "hunks": [
                {
                  "old_start": 12, "old_lines": 1, "new_start": 12, "new_lines": 1,
                  "lines": [
                    { "kind": "context", "text": "def ingest(message):", "old_number": 11, "new_number": 11 },
                    { "kind": "removed", "text": "    for _ in range(10):", "old_number": 12 },
                    { "kind": "added", "text": "    for _ in range(3):", "new_number": 12 }
                  ]
                }
              ]
            }

        """
    }

    private func proposalInvariantJSON() -> String {
        """

            {
              "predicate_id": "py.dlq.requires_handler",
              "title": "DLQ writes must be acknowledged",
              "verdict": "warn",
              "message": "Add an ack() before exiting the retry loop.",
              "evidence": [
                { "kind": "atom", "atom_id": "0011223344556677889900aabbccddeeff112233445566778899aabbccddeeff" },
                { "kind": "citation", "url": "https://internal.example/runbooks/dlq", "title": "DLQ runbook" },
                { "kind": "text", "message": "See conventions doc." }
              ],
              "confidence": 0.83,
              "directory_path": "src/order_ingestor",
              "archivist_source_date": "2026-03-12"
            }

        """
    }

    private func assertProposalFields(_ proposal: FlowSliceProposal) {
        XCTAssertEqual(proposal.id, "slice_abc")
        XCTAssertEqual(proposal.state, .underReview)
        XCTAssertEqual(proposal.atoms.count, 1)
        XCTAssertTrue(proposal.conflicts.isEmpty)
        XCTAssertEqual(proposal.atoms.first?.hunks.first?.lines.count, 3)
        XCTAssertEqual(proposal.invariants.first?.verdict, .warn)
        XCTAssertEqual(proposal.invariants.first?.evidence.count, 3)
        XCTAssertEqual(proposal.requiredTests.first?.status, .passed)
        XCTAssertEqual(proposal.approvalChain.first?.role, .captain)
        XCTAssertEqual(proposal.receipts.first?.status, .pass)
    }

    func testConflictRoundTripsThroughSnakeCaseJSON() throws {
        let json = """
        {
          "conflict_id": "conflict-1",
          "atom_a": {
            "atom_id": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "sequence": 0,
            "display_path": "src/router.ts",
            "summary": "Adds billing middleware.",
            "principal": "agent-a",
            "persona": "fixer",
            "hunks": []
          },
          "atom_b": {
            "atom_id": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            "sequence": 1,
            "display_path": "src/router.ts",
            "summary": "Adds audit middleware.",
            "principal": "agent-b",
            "persona": "archivist",
            "hunks": []
          },
          "overlap_kind": "semantic",
          "suggested_resolutions": [
            {
              "kind": "manual_merge",
              "title": "Merge middleware order",
              "summary": "Keep auth before audit and billing.",
              "is_recommended": true
            }
          ],
          "summary": "Both atoms alter route middleware semantics."
        }
        """

        let conflict = try JSONDecoder().decode(FlowConflict.self, from: Data(json.utf8))
        XCTAssertEqual(conflict.id, "conflict-1")
        XCTAssertEqual(conflict.overlapKind, .semanticIntent)
        XCTAssertEqual(conflict.suggestedResolutions.first?.kind, .manualMerge)
        XCTAssertEqual(conflict.suggestedResolutions.first?.isRecommended, true)

        let encoded = try JSONEncoder().encode(conflict)
        let object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        XCTAssertNotNil(object?["atom_a"])
        XCTAssertNotNil(object?["atom_b"])
        XCTAssertEqual(object?["overlap_kind"] as? String, "semantic_intent")
        XCTAssertNotNil(object?["suggested_resolutions"])
    }

    func testEvidenceVariantsRoundTrip() throws {
        let evidences: [FlowInvariantEvidence] = [
            .atom(atomId: "a"),
            .citation(url: "https://example.com", title: "ex"),
            .text(message: "hello")
        ]
        for value in evidences {
            let data = try JSONEncoder().encode(value)
            let decoded = try JSONDecoder().decode(FlowInvariantEvidence.self, from: data)
            XCTAssertEqual(value, decoded)
        }
    }

    func testWithdrawnEnvelopeUsesSnakeCase() throws {
        let event = FlowSliceWithdrawnEvent(sliceId: "s-1", reason: "atoms invalidated")
        let json = try JSONEncoder().encode(event)
        let object = try JSONSerialization.jsonObject(with: json) as? [String: Any]
        XCTAssertNotNil(object?["slice_id"])
        XCTAssertEqual(object?["slice_id"] as? String, "s-1")
        XCTAssertEqual(object?["reason"] as? String, "atoms invalidated")
    }

    func testDecisionUsesDeferKey() throws {
        let decision = FlowSliceDecision(
            sliceId: "s-1",
            kind: .deferReview,
            principal: "riley",
            timestamp: "2026-04-27T12:00:00Z"
        )
        let json = try JSONEncoder().encode(decision)
        let object = try JSONSerialization.jsonObject(with: json) as? [String: Any]
        XCTAssertEqual(object?["kind"] as? String, "defer")
        XCTAssertEqual(object?["slice_id"] as? String, "s-1")
    }

    func testConflictDecisionUsesSnakeCaseKeys() throws {
        let decision = FlowConflictDecision(
            sliceId: "s-1",
            conflictId: "conflict-1",
            kind: .acceptBoth,
            principal: "riley",
            timestamp: "2026-04-27T12:00:00Z"
        )
        let json = try JSONEncoder().encode(decision)
        let object = try JSONSerialization.jsonObject(with: json) as? [String: Any]
        XCTAssertEqual(object?["slice_id"] as? String, "s-1")
        XCTAssertEqual(object?["conflict_id"] as? String, "conflict-1")
        XCTAssertEqual(object?["kind"] as? String, "accept_both")
    }
}
