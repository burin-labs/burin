//
//  TriggerTimelineModels.swift
//  burin
//
//  Wire shape mirrors `harn-vm`'s `RunActionGraphNodeRecord` /
//  `RunActionGraphEdgeRecord` so each orchestrator action-graph update can be
//  rendered as a chronological trigger timeline (#176).
//

import BurinCore
import Foundation

enum TriggerTimelineNodeKind: String, Codable, CaseIterable, Equatable, Sendable {
    case run
    case trigger
    case predicate
    case triggerPredicate = "trigger_predicate"
    case stage
    case worker
    case dispatch
    case a2aHop = "a2a_hop"
    case handoff
    case workerEnqueue = "worker_enqueue"
    case retry
    case dlq
    case approval
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = TriggerTimelineNodeKind(rawValue: raw) ?? .unknown
    }

    var displayName: String {
        switch self {
        case .run: return String(localized: "Run")
        case .trigger: return String(localized: "Trigger")
        case .predicate, .triggerPredicate: return String(localized: "Predicate")
        case .stage: return String(localized: "Stage")
        case .worker: return String(localized: "Worker")
        case .dispatch: return String(localized: "Dispatch")
        case .a2aHop: return String(localized: "Remote agent")
        case .handoff: return String(localized: "Handoff")
        case .workerEnqueue: return String(localized: "Queued")
        case .retry: return String(localized: "Retry")
        case .dlq: return String(localized: "Needs attention")
        case .approval: return String(localized: "Approval")
        case .unknown: return String(localized: "Step")
        }
    }
}

enum TriggerTimelineEdgeKind: String, Codable, Equatable, Sendable {
    case entry
    case triggerDispatch = "trigger_dispatch"
    case a2aDispatch = "a2a_dispatch"
    case predicateGate = "predicate_gate"
    case replayChain = "replay_chain"
    case transition
    case delegates
    case retry
    case dlqMove = "dlq_move"
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = TriggerTimelineEdgeKind(rawValue: raw) ?? .unknown
    }

    var crossesTrustBoundary: Bool {
        self == .a2aDispatch
    }
}

struct TriggerTimelineNode: Identifiable, Equatable, Codable, Sendable {
    let id: String
    let label: String
    let kind: TriggerTimelineNodeKind
    let status: String
    let outcome: String
    let traceID: String?
    let stageID: String?
    let nodeID: String?
    let workerID: String?
    let runID: String?
    let runPath: String?
    let occurredAtMs: Int64?
    let metadata: [String: JSONValue]

    enum CodingKeys: String, SnakeCaseCodingKey {
        case id, label, kind, status, outcome, traceID, stageID, nodeID, workerID, runID, runPath,
            occurredAtMs, metadata
    }

    var name: String? {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var title: String { name ?? kind.displayName }

    var isTerminal: Bool {
        kind == .dlq || ["succeeded", "success", "failed", "error", "completed"].contains(status.lowercased())
    }

    var displayTimestamp: String {
        guard let occurredAtMs else { return "" }
        let date = Date(timeIntervalSince1970: TimeInterval(occurredAtMs) / 1000)
        return date.formatted(date: .omitted, time: .standard)
    }

    var rawJSONForInspection: String {
        let payload: [String: JSONValue] = [
            "id": .string(id),
            "label": .string(label),
            "kind": .string(kind.rawValue),
            "status": .string(status),
            "outcome": .string(outcome),
            "metadata": .object(metadata)
        ]
        return JSONValue.object(payload).prettyText
    }

    var remoteRunGraphPointer: String? {
        let candidates = [
            metadata["a2a.run_graph_ptr"]?.stringValue,
            metadata["run_graph_ptr"]?.stringValue,
            metadata["graph_ptr"]?.stringValue
        ]
        return candidates.compactMap { $0 }.first { !$0.isEmpty }
    }

    var remoteAgent: String? {
        let candidates = [
            metadata["a2a.agent"]?.stringValue,
            metadata["agent"]?.stringValue,
            metadata["target_uri"]?.stringValue
        ]
        return candidates.compactMap { $0 }.first { !$0.isEmpty }
    }

    var dlqEventID: String? {
        guard kind == .dlq else { return nil }
        return metadata["event_id"]?.stringValue ?? metadata["trigger_event_id"]?.stringValue
    }

    var handoffSource: String? {
        let raw = metadata["source_persona"]?.stringValue
            ?? metadata["source"]?.stringValue
            ?? metadata["handoff"]?.objectValue?["source_persona"]?.stringValue
        return redactedHandoffValue(raw)
    }

    var handoffTarget: String? {
        let target = metadata["handoff"]?.objectValue?["target_persona_or_human"]?.objectValue
        let raw = metadata["target"]?.stringValue
            ?? metadata["target_persona"]?.stringValue
            ?? target?["label"]?.stringValue
            ?? target?["id"]?.stringValue
        return redactedHandoffValue(raw)
    }

    var handoffReason: String? {
        let raw = metadata["reason"]?.stringValue
            ?? metadata["handoff"]?.objectValue?["reason"]?.stringValue
        return redactedHandoffValue(raw)
    }

    var handoffTask: String? {
        let raw = metadata["task"]?.stringValue
            ?? metadata["handoff"]?.objectValue?["task"]?.stringValue
        return redactedHandoffValue(raw)
    }

    private func redactedHandoffValue(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return AgentHandoffRedactor.redacted(value)
    }
}

struct TriggerTimelineEdge: Identifiable, Equatable, Codable, Sendable {
    let fromID: String
    let toID: String
    let kind: TriggerTimelineEdgeKind
    let label: String?

    var id: String { "\(fromID)->\(toID):\(kind.rawValue)" }

    enum CodingKeys: String, SnakeCaseCodingKey { case fromID, toID, kind, label }
}

struct RemoteTimelinePointer: Identifiable, Equatable, Codable, Sendable {
    let nodeID: String
    let runGraphPtr: String
    let agent: String?

    var id: String { "\(nodeID):\(runGraphPtr)" }

    enum CodingKeys: String, SnakeCaseCodingKey { case nodeID, runGraphPtr, agent }
}

struct TriggerTimelineSnapshot: Equatable, Codable, Sendable {
    let traceID: String?
    let runID: String?
    let workflowID: String?
    let status: String?
    let lastUpdatedAtMs: Int64?
    let nodes: [TriggerTimelineNode]
    let edges: [TriggerTimelineEdge]
    let remotePointers: [RemoteTimelinePointer]

    enum CodingKeys: String, SnakeCaseCodingKey {
        case traceID, runID, workflowID, status, lastUpdatedAtMs, nodes, edges, remotePointers
    }

    static let empty = TriggerTimelineSnapshot(
        traceID: nil,
        runID: nil,
        workflowID: nil,
        status: nil,
        lastUpdatedAtMs: nil,
        nodes: [],
        edges: [],
        remotePointers: []
    )

    var isEmpty: Bool { nodes.isEmpty }
}

/// One assembled timeline row — a node plus the inbound edge that placed it
/// after its predecessor. The view treats the predecessor's edge as the
/// connector between rows so trust-boundary edges (A2A dispatch) can render a
/// dashed divider above the destination node.
struct TriggerTimelineRow: Identifiable, Equatable {
    let node: TriggerTimelineNode
    let inboundEdge: TriggerTimelineEdge?
    let depth: Int

    var id: String { node.id }
}

enum TriggerTimelineRowFactory {
    /// Topologically order the snapshot's nodes by walking edges from each root,
    /// breaking ties on `occurred_at_ms` then label so the rendering order is
    /// stable across re-fetches even when timestamps collide.
    static func rows(from snapshot: TriggerTimelineSnapshot) -> [TriggerTimelineRow] {
        guard !snapshot.nodes.isEmpty else { return [] }

        let nodesByID = Dictionary(uniqueKeysWithValues: snapshot.nodes.map { ($0.id, $0) })
        var inboundByNode: [String: [TriggerTimelineEdge]] = [:]
        var outboundByNode: [String: [TriggerTimelineEdge]] = [:]
        for edge in snapshot.edges {
            inboundByNode[edge.toID, default: []].append(edge)
            outboundByNode[edge.fromID, default: []].append(edge)
        }
        var context = WalkContext(nodesByID: nodesByID, outboundByNode: outboundByNode)

        let rootIDs = snapshot.nodes
            .map(\.id)
            .filter { (inboundByNode[$0] ?? []).isEmpty }
            .sorted { lhs, rhs in
                preferredOrder(lhs: nodesByID[lhs], rhs: nodesByID[rhs])
            }

        for rootID in rootIDs {
            walk(nodeID: rootID, depth: 0, inboundEdge: nil, in: &context)
        }

        // Append any nodes left unvisited (cycles or detached subgraphs) so the
        // user still sees them rather than silently dropping data.
        let remaining = snapshot.nodes
            .filter { !context.visited.contains($0.id) }
            .sorted { lhs, rhs in preferredOrder(lhs: lhs, rhs: rhs) }
        for node in remaining {
            walk(
                nodeID: node.id,
                depth: 0,
                inboundEdge: inboundByNode[node.id]?.first,
                in: &context
            )
        }

        return context.rows
    }

    private struct WalkContext {
        let nodesByID: [String: TriggerTimelineNode]
        let outboundByNode: [String: [TriggerTimelineEdge]]
        var rows: [TriggerTimelineRow] = []
        var visited: Set<String> = []
    }

    private static func walk(
        nodeID: String,
        depth: Int,
        inboundEdge: TriggerTimelineEdge?,
        in context: inout WalkContext
    ) {
        guard !context.visited.contains(nodeID), let node = context.nodesByID[nodeID] else { return }
        context.visited.insert(nodeID)
        context.rows.append(TriggerTimelineRow(node: node, inboundEdge: inboundEdge, depth: depth))

        let children = (context.outboundByNode[nodeID] ?? []).sorted { lhs, rhs in
            preferredOrder(lhs: context.nodesByID[lhs.toID], rhs: context.nodesByID[rhs.toID])
        }
        for edge in children {
            walk(nodeID: edge.toID, depth: depth + 1, inboundEdge: edge, in: &context)
        }
    }

    private static func preferredOrder(lhs: TriggerTimelineNode?, rhs: TriggerTimelineNode?) -> Bool {
        switch (lhs?.occurredAtMs, rhs?.occurredAtMs) {
        case let (left?, right?) where left != right:
            return left < right
        default:
            return (lhs?.label ?? "") < (rhs?.label ?? "")
        }
    }
}

enum TriggerTimelineLoadState: Equatable {
    case idle
    case loading
    case loaded(snapshot: TriggerTimelineSnapshot, lastFetchedAt: Date)
    case empty(message: String)
    case failed(message: String)
}

enum RemoteTimelineFetchStatus: Equatable {
    case pending
    case fetching
    case loaded(TriggerTimelineSnapshot)
    case failed(message: String)
}
