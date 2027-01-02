import XCTest
@testable import BurinApp

final class TriggerTimelineModelsTests: XCTestCase {
    func testSnapshotDecodesAllNodeAndEdgeKinds() throws {
        let data = Data(fixtureSnapshot.utf8)
        let snapshot = try JSONDecoder().decode(TriggerTimelineSnapshot.self, from: data)

        XCTAssertEqual(snapshot.traceID, "trace_abc")
        XCTAssertEqual(snapshot.runID, "run_1")
        XCTAssertEqual(snapshot.workflowID, "summarize_workflow")
        XCTAssertEqual(snapshot.status, "failed")
        XCTAssertEqual(snapshot.lastUpdatedAtMs, 1_730_000_002_500)
        XCTAssertEqual(snapshot.nodes.count, 5)

        let kinds = snapshot.nodes.map(\.kind)
        XCTAssertTrue(kinds.contains(.trigger))
        XCTAssertTrue(kinds.contains(.triggerPredicate))
        XCTAssertTrue(kinds.contains(.dispatch))
        XCTAssertTrue(kinds.contains(.a2aHop))
        XCTAssertTrue(kinds.contains(.dlq))

        let edgeKinds = snapshot.edges.map(\.kind)
        XCTAssertEqual(edgeKinds, [.predicateGate, .triggerDispatch, .a2aDispatch, .dlqMove])

        let a2aHop = snapshot.nodes.first(where: { $0.kind == .a2aHop })
        XCTAssertEqual(a2aHop?.remoteRunGraphPointer, "https://example/graph/abc")
        XCTAssertEqual(a2aHop?.remoteAgent, "classifier@example")

        let dlq = snapshot.nodes.first(where: { $0.kind == .dlq })
        XCTAssertEqual(dlq?.dlqEventID, "evt_dlq")
        XCTAssertTrue(dlq?.isTerminal == true)

        XCTAssertEqual(snapshot.remotePointers.count, 1)
        XCTAssertEqual(snapshot.remotePointers.first?.runGraphPtr, "https://example/graph/abc")
    }

    func testRowFactoryWalksFromRootsAndPropagatesEdges() throws {
        let snapshot = try decode(fixtureSnapshot)
        let rows = TriggerTimelineRowFactory.rows(from: snapshot)

        XCTAssertEqual(rows.count, snapshot.nodes.count)
        XCTAssertEqual(rows.first?.node.kind, .trigger)
        XCTAssertEqual(rows.first?.inboundEdge, nil)
        XCTAssertEqual(rows.last?.node.kind, .dlq)

        let a2aRow = try XCTUnwrap(rows.first(where: { $0.node.kind == .a2aHop }))
        XCTAssertEqual(a2aRow.inboundEdge?.kind, .a2aDispatch)
        XCTAssertTrue(a2aRow.inboundEdge?.kind.crossesTrustBoundary == true)
    }

    func testRowFactoryAppendsDetachedNodesSoNothingIsDropped() throws {
        let snapshot = TriggerTimelineSnapshot(
            traceID: "trace_x",
            runID: nil,
            workflowID: nil,
            status: nil,
            lastUpdatedAtMs: nil,
            nodes: [
                makeNode(id: "a", kind: .trigger, occurredAtMs: 100),
                makeNode(id: "b", kind: .dispatch, occurredAtMs: 200),
                makeNode(id: "orphan", kind: .retry, occurredAtMs: 300)
            ],
            edges: [
                TriggerTimelineEdge(fromID: "a", toID: "b", kind: .triggerDispatch, label: nil)
            ],
            remotePointers: []
        )

        let rows = TriggerTimelineRowFactory.rows(from: snapshot)
        XCTAssertEqual(rows.map(\.node.id), ["a", "b", "orphan"])
    }

    func testRowFactoryDoesNotInfinitelyLoopOnCycles() throws {
        let snapshot = TriggerTimelineSnapshot(
            traceID: "trace_x",
            runID: nil,
            workflowID: nil,
            status: nil,
            lastUpdatedAtMs: nil,
            nodes: [
                makeNode(id: "a", kind: .trigger, occurredAtMs: 100),
                makeNode(id: "b", kind: .dispatch, occurredAtMs: 200)
            ],
            edges: [
                TriggerTimelineEdge(fromID: "a", toID: "b", kind: .triggerDispatch, label: nil),
                TriggerTimelineEdge(fromID: "b", toID: "a", kind: .replayChain, label: nil)
            ],
            remotePointers: []
        )

        let rows = TriggerTimelineRowFactory.rows(from: snapshot)
        XCTAssertEqual(Set(rows.map(\.node.id)), ["a", "b"])
    }

    func testUnknownKindFallsBackToUnknown() throws {
        let payload = """
        {
          "trace_id": "t",
          "nodes": [{
            "id": "x", "label": "x", "kind": "totally_new_kind",
            "status": "ok", "outcome": "ok", "metadata": {}
          }],
          "edges": [{
            "from_id": "x", "to_id": "x", "kind": "totally_new_edge"
          }],
          "remote_pointers": []
        }
        """
        let snapshot = try decode(payload)
        XCTAssertEqual(snapshot.nodes.first?.kind, .unknown)
        XCTAssertEqual(snapshot.edges.first?.kind, .unknown)
    }

    func testStepWithoutALabelIsNamedAfterItsKind() throws {
        let snapshot = try decode("""
        {
          "trace_id": "t",
          "nodes": [
            { "id": "retry:b:e:1", "label": "", "kind": "retry", "status": "scheduled",
              "outcome": "retry", "metadata": { "delay_ms": 500 } },
            { "id": "approval:b:e", "label": "  ", "kind": "approval", "status": "waiting",
              "outcome": "request_approval", "metadata": {} },
            { "id": "dispatch:b:e:1", "label": "summarize_issue", "kind": "dispatch",
              "status": "ok", "outcome": "ok", "metadata": {} }
          ],
          "edges": [],
          "remote_pointers": []
        }
        """)

        XCTAssertEqual(snapshot.nodes.map(\.title), ["Retry", "Approval", "summarize_issue"])
    }

    func testHandoffNodeDecodesStructuredMetadata() throws {
        let payload = """
        {
          "trace_id": "t",
          "nodes": [{
            "id": "handoff:1",
            "label": "planner -> reviewer",
            "kind": "handoff",
            "status": "pending",
            "outcome": "blocked",
            "metadata": {
              "handoff": {
                "source_persona": "planner",
                "target_persona_or_human": {
                  "kind": "human",
                  "label": "Reviewer"
                },
                "task": "Review parser migration",
                "reason": "Needs product judgement"
              }
            }
          }],
          "edges": [],
          "remote_pointers": []
        }
        """
        let snapshot = try decode(payload)
        let node = try XCTUnwrap(snapshot.nodes.first)

        XCTAssertEqual(node.kind, .handoff)
        XCTAssertEqual(node.handoffSource, "planner")
        XCTAssertEqual(node.handoffTarget, "Reviewer")
        XCTAssertEqual(node.handoffTask, "Review parser migration")
        XCTAssertEqual(node.handoffReason, "Needs product judgement")
    }

    func testHandoffNodeRedactsStructuredMetadataSecrets() throws {
        let payload = """
        {
          "trace_id": "t",
          "nodes": [{
            "id": "handoff:1",
            "label": "planner -> reviewer",
            "kind": "handoff",
            "status": "pending",
            "outcome": "blocked",
            "metadata": {
              "handoff": {
                "source_persona": "planner",
                "target_persona_or_human": {
                  "kind": "human",
                  "label": "Reviewer"
                },
                "task": "Review sk-testsecret0123456789abcd",
                "reason": "Token gho_testsecret0123456789abcdefghijklmnop leaked"
              }
            }
          }],
          "edges": [],
          "remote_pointers": []
        }
        """
        let node = try XCTUnwrap(decode(payload).nodes.first)

        XCTAssertEqual(node.handoffTask, "Review [redacted]")
        XCTAssertEqual(node.handoffReason, "Token [redacted] leaked")
    }

    private func decode(_ json: String) throws -> TriggerTimelineSnapshot {
        try JSONDecoder().decode(TriggerTimelineSnapshot.self, from: Data(json.utf8))
    }

    private func makeNode(
        id: String,
        kind: TriggerTimelineNodeKind,
        occurredAtMs: Int64
    ) -> TriggerTimelineNode {
        TriggerTimelineNode(
            id: id,
            label: id,
            kind: kind,
            status: "ok",
            outcome: "ok",
            traceID: nil,
            stageID: nil,
            nodeID: nil,
            workerID: nil,
            runID: nil,
            runPath: nil,
            occurredAtMs: occurredAtMs,
            metadata: [:]
        )
    }

    private let fixtureSnapshot: String = """
    {
      "trace_id": "trace_abc",
      "run_id": "run_1",
      "workflow_id": "summarize_workflow",
      "status": "failed",
      "last_updated_at_ms": 1730000002500,
      "nodes": [
        {
          "id": "trigger:1",
          "label": "github:issue.opened",
          "kind": "trigger",
          "status": "received",
          "outcome": "verified",
          "trace_id": "trace_abc",
          "stage_id": null,
          "node_id": null,
          "worker_id": null,
          "run_id": "run_1",
          "run_path": null,
          "occurred_at_ms": 1730000000000,
          "metadata": { "provider": "github" }
        },
        {
          "id": "predicate:1",
          "label": "is_repo_active",
          "kind": "trigger_predicate",
          "status": "ok",
          "outcome": "true",
          "trace_id": "trace_abc",
          "stage_id": null,
          "node_id": null,
          "worker_id": null,
          "run_id": "run_1",
          "run_path": null,
          "occurred_at_ms": 1730000000500,
          "metadata": { "model": "local-gemma4-26b", "cost_usd": 0.0001 }
        },
        {
          "id": "dispatch:1",
          "label": "summarize_issue",
          "kind": "dispatch",
          "status": "dispatched",
          "outcome": "ok",
          "trace_id": "trace_abc",
          "stage_id": null,
          "node_id": null,
          "worker_id": "worker_1",
          "run_id": "run_1",
          "run_path": null,
          "occurred_at_ms": 1730000001000,
          "metadata": {}
        },
        {
          "id": "a2a:1",
          "label": "remote-agent.classify",
          "kind": "a2a_hop",
          "status": "running",
          "outcome": "in_flight",
          "trace_id": "trace_abc",
          "stage_id": null,
          "node_id": null,
          "worker_id": null,
          "run_id": "run_1",
          "run_path": null,
          "occurred_at_ms": 1730000001500,
          "metadata": {
            "a2a.agent": "classifier@example",
            "a2a.run_graph_ptr": "https://example/graph/abc"
          }
        },
        {
          "id": "dlq:1",
          "label": "summarize_issue",
          "kind": "dlq",
          "status": "dlq",
          "outcome": "provider_5xx",
          "trace_id": "trace_abc",
          "stage_id": null,
          "node_id": null,
          "worker_id": null,
          "run_id": "run_1",
          "run_path": null,
          "occurred_at_ms": 1730000002000,
          "metadata": { "event_id": "evt_dlq" }
        }
      ],
      "edges": [
        { "from_id": "trigger:1", "to_id": "predicate:1", "kind": "predicate_gate" },
        { "from_id": "predicate:1", "to_id": "dispatch:1", "kind": "trigger_dispatch" },
        { "from_id": "dispatch:1", "to_id": "a2a:1", "kind": "a2a_dispatch" },
        { "from_id": "a2a:1", "to_id": "dlq:1", "kind": "dlq_move" }
      ],
      "remote_pointers": [
        {
          "node_id": "a2a:1",
          "run_graph_ptr": "https://example/graph/abc",
          "agent": "classifier@example"
        }
      ]
    }
    """
}
