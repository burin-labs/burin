import SwiftUI
import XCTest
@testable import BurinApp
@testable import BurinCore

@MainActor
final class TriggerTimelineViewTests: XCTestCase {
    /// Render-snapshot guard: the timeline must not crash for the
    /// orchestrator node kinds the sidebar gives custom treatment.
    func testRendersAllNodeKindsWithoutCrash() throws {
        let snapshot = TriggerTimelineSnapshot(
            traceID: "trace_render",
            runID: "run_render",
            workflowID: "render_workflow",
            status: "running",
            lastUpdatedAtMs: nil,
            nodes: makeNodesForAllKinds(),
            edges: makeEdgesForAllKinds(),
            remotePointers: [
                RemoteTimelinePointer(
                    nodeID: "a2a:1",
                    runGraphPtr: "https://example/graph/abc",
                    agent: "remote@example"
                )
            ]
        )
        let view = TriggerTimelineView(
            snapshot: snapshot,
            remoteSegments: ["a2a:1:https://example/graph/abc": .pending],
            lastFetchedAt: Date(timeIntervalSince1970: 1_730_000_000),
            onReplayDLQ: { _ in },
            onJumpToDLQ: { _ in }
        )

        let host = NSHostingController(rootView: view)
        host.view.frame = CGRect(x: 0, y: 0, width: 540, height: 720)
        host.view.layoutSubtreeIfNeeded()

        XCTAssertGreaterThan(host.view.bounds.height, 0)
    }

    func testEmptySnapshotShowsPlaceholder() {
        let view = TriggerTimelineView(
            snapshot: .empty,
            remoteSegments: [:],
            lastFetchedAt: nil,
            onReplayDLQ: nil,
            onJumpToDLQ: nil
        )
        let host = NSHostingController(rootView: view)
        host.view.frame = CGRect(x: 0, y: 0, width: 320, height: 200)
        host.view.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.view.bounds.height, 0)
    }

    private struct NodeSpec {
        let kind: TriggerTimelineNodeKind
        let id: String
        let status: String
    }

    private func makeNodesForAllKinds() -> [TriggerTimelineNode] {
        let kinds: [NodeSpec] = [
            NodeSpec(kind: .trigger, id: "trigger:1", status: "received"),
            NodeSpec(kind: .triggerPredicate, id: "predicate:1", status: "ok"),
            NodeSpec(kind: .dispatch, id: "dispatch:1", status: "dispatched"),
            NodeSpec(kind: .a2aHop, id: "a2a:1", status: "running"),
            NodeSpec(kind: .handoff, id: "handoff:1", status: "pending"),
            NodeSpec(kind: .dlq, id: "dlq:1", status: "dlq")
        ]
        return kinds.enumerated().map { offset, entry in
            let kind = entry.kind
            let id = entry.id
            let status = entry.status
            var metadata: [String: JSONValue] = [:]
            if kind == .a2aHop {
                metadata["a2a.agent"] = .string("remote@example")
                metadata["a2a.run_graph_ptr"] = .string("https://example/graph/abc")
            }
            if kind == .dlq {
                metadata["event_id"] = .string("evt_dlq")
            }
            if kind == .handoff {
                metadata["handoff"] = .object([
                    "source_persona": .string("planner"),
                    "target_persona_or_human": .object([
                        "kind": .string("human"),
                        "label": .string("Reviewer")
                    ]),
                    "task": .string("Review parser migration"),
                    "reason": .string("Needs product judgement")
                ])
            }
            return TriggerTimelineNode(
                id: id,
                label: id,
                kind: kind,
                status: status,
                outcome: kind == .triggerPredicate ? "true" : status,
                traceID: "trace_render",
                stageID: nil,
                nodeID: nil,
                workerID: nil,
                runID: "run_render",
                runPath: nil,
                occurredAtMs: 1_730_000_000_000 + Int64(offset * 500),
                metadata: metadata
            )
        }
    }

    private func makeEdgesForAllKinds() -> [TriggerTimelineEdge] {
        [
            TriggerTimelineEdge(fromID: "trigger:1", toID: "predicate:1", kind: .predicateGate, label: nil),
            TriggerTimelineEdge(fromID: "predicate:1", toID: "dispatch:1", kind: .triggerDispatch, label: nil),
            TriggerTimelineEdge(fromID: "dispatch:1", toID: "a2a:1", kind: .a2aDispatch, label: nil),
            TriggerTimelineEdge(fromID: "a2a:1", toID: "handoff:1", kind: .delegates, label: nil),
            TriggerTimelineEdge(fromID: "handoff:1", toID: "dlq:1", kind: .dlqMove, label: nil)
        ]
    }
}
