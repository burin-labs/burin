//
//  TriggerTimelineView.swift
//  burin
//
//  Renders the orchestrator action graph as a chronological trigger timeline:
//  webhook → predicate → dispatch → A2A hop (across a trust-boundary divider)
//  → result or DLQ. Live-updates from `HarnTriggerTimelineStreamer` (#176).
//

import SwiftUI

struct TriggerTimelineView: View {
    let snapshot: TriggerTimelineSnapshot
    let remoteSegments: [String: RemoteTimelineFetchStatus]
    let lastFetchedAt: Date?
    let onReplayDLQ: ((TriggerTimelineNode) -> Void)?
    let onJumpToDLQ: ((TriggerTimelineNode) -> Void)?

    @State private var selectedNodeID: String?
    @State private var inspectingNode: TriggerTimelineNode?
    @FocusState private var keyboardFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            header

            if rows.isEmpty {
                placeholder(String(localized: "No orchestrator activity recorded for this run."))
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { _, row in
                        timelineRow(row)
                    }
                }
                .padding(BurinSpacing.sm)
                .background(BurinColors.surfaceSubtle)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .focusable()
                .focused($keyboardFocused)
                .onKeyPress(.downArrow) { handleNavigate(by: 1); return .handled }
                .onKeyPress(.upArrow) { handleNavigate(by: -1); return .handled }
                .onKeyPress("j") { handleNavigate(by: 1); return .handled }
                .onKeyPress("k") { handleNavigate(by: -1); return .handled }
                .onKeyPress(.return) { handleEnter(); return .handled }
                .onAppear { keyboardFocused = true }
            }
        }
        .sheet(item: $inspectingNode) { node in
            TriggerTimelineNodeInspector(node: node)
        }
    }

    private var rows: [TriggerTimelineRow] {
        TriggerTimelineRowFactory.rows(from: snapshot)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Trigger timeline")
                .font(.burin(BurinFontSize.body, weight: .semibold))
            if let workflow = snapshot.workflowID {
                Text(workflow)
                    .font(.burin(BurinFontSize.micro, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            Spacer()
            if let lastFetchedAt {
                Text("updated \(lastFetchedAt.formatted(date: .omitted, time: .standard))")
                    .font(.burin(BurinFontSize.micro, design: .monospaced))
                    .foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder
    private func timelineRow(_ row: TriggerTimelineRow) -> some View {
        if row.inboundEdge?.kind.crossesTrustBoundary == true {
            trustBoundaryDivider
        }

        Button {
            select(row.node.id)
            inspectingNode = row.node
        } label: {
            HStack(alignment: .top, spacing: BurinSpacing.sm) {
                connectorColumn(for: row)
                nodeBody(row: row)
            }
            .padding(.vertical, BurinSpacing.xs)
            .padding(.horizontal, BurinSpacing.xs)
            .background(selectedNodeID == row.node.id ? BurinColors.surfaceSelected : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(row.node.label) — \(row.node.kind.rawValue)")

        remoteSegment(for: row.node)
    }

    private func connectorColumn(for row: TriggerTimelineRow) -> some View {
        VStack(spacing: 0) {
            Image(systemName: row.node.kind.iconName)
                .font(.system(size: BurinFontSize.subheadline, weight: .semibold))
                .foregroundColor(row.node.kind.iconTint(for: row.node))
                .frame(width: 18, height: 18)
                .padding(2)
                .background(BurinColors.surfaceChrome)
                .clipShape(Circle())
            Rectangle()
                .fill(BurinColors.borderSubtle)
                .frame(width: 1)
                .frame(maxHeight: .infinity)
        }
        .padding(.leading, CGFloat(row.depth) * 8)
    }

    private func nodeBody(row: TriggerTimelineRow) -> some View {
        VStack(alignment: .leading, spacing: BurinSpacing.xxs) {
            HStack(alignment: .firstTextBaseline) {
                Text(row.node.label.isEmpty ? row.node.id : row.node.label)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: BurinSpacing.sm)
                statusPill(for: row.node)
            }
            HStack(spacing: BurinSpacing.xs) {
                Text(row.node.kind.displayName)
                    .font(.burin(BurinFontSize.micro, weight: .semibold))
                    .foregroundColor(row.node.kind.iconTint(for: row.node))
                if !row.node.outcome.isEmpty {
                    Text(row.node.outcome)
                        .font(.burin(BurinFontSize.micro))
                        .foregroundColor(.secondary)
                }
                if !row.node.displayTimestamp.isEmpty {
                    Text(row.node.displayTimestamp)
                        .font(.burin(BurinFontSize.micro, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                if let agent = row.node.remoteAgent, row.node.kind == .a2aHop {
                    Text("→ \(agent)")
                        .font(.burin(BurinFontSize.micro, design: .monospaced))
                        .foregroundColor(BurinColors.accent)
                }
            }
            if row.node.kind == .handoff {
                handoffSummary(for: row.node)
            }
            if row.node.kind == .dlq {
                dlqActions(for: row.node)
            }
        }
    }

    @ViewBuilder
    private func handoffSummary(for node: TriggerTimelineNode) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let source = node.handoffSource, let target = node.handoffTarget {
                Text("\(source) -> \(target)")
                    .font(.burin(BurinFontSize.micro, design: .monospaced))
                    .foregroundColor(BurinColors.accent)
            }
            if let task = node.handoffTask, !task.isEmpty {
                Text(task)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            if let reason = node.handoffReason, !reason.isEmpty {
                Text(reason)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.top, 2)
    }

    private func dlqActions(for node: TriggerTimelineNode) -> some View {
        HStack(spacing: BurinSpacing.xs) {
            Button("Replay") {
                onReplayDLQ?(node)
            }
            .buttonStyle(.burinPrimary)
            .controlSize(.mini)

            Button("View in DLQ") {
                onJumpToDLQ?(node)
            }
            .buttonStyle(.burinStandard)
            .controlSize(.mini)
        }
        .padding(.top, BurinSpacing.xs)
    }

    private func statusPill(for node: TriggerTimelineNode) -> some View {
        Text(node.status.uppercased())
            .font(.burin(BurinFontSize.micro, weight: .semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(node.kind.statusColor(for: node.status).opacity(0.18))
            .foregroundColor(node.kind.statusColor(for: node.status))
            .clipShape(Capsule())
    }

    private var trustBoundaryDivider: some View {
        HStack(spacing: BurinSpacing.xs) {
            Image(systemName: "lock.shield")
                .font(.system(size: BurinFontSize.micro, weight: .semibold))
                .foregroundColor(BurinColors.accent)
            Rectangle()
                .fill(BurinColors.accent.opacity(0.6))
                .frame(height: 1)
                .overlay(
                    GeometryReader { proxy in
                        Path { path in
                            let dashLength: CGFloat = 4
                            var x: CGFloat = 0
                            while x < proxy.size.width {
                                path.move(to: CGPoint(x: x, y: 0))
                                path.addLine(to: CGPoint(x: x + dashLength, y: 0))
                                x += dashLength * 2
                            }
                        }
                        .stroke(BurinColors.accent, lineWidth: 1)
                    }
                )
            Text("trust boundary — A2A")
                .font(.burin(BurinFontSize.micro, weight: .semibold))
                .foregroundColor(BurinColors.accent)
        }
        .padding(.vertical, BurinSpacing.xs)
    }

    @ViewBuilder
    private func remoteSegment(for node: TriggerTimelineNode) -> some View {
        let pointers = snapshot.remotePointers.filter { $0.nodeID == node.id }
        ForEach(pointers) { pointer in
            HStack(spacing: BurinSpacing.xs) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: BurinFontSize.micro, weight: .semibold))
                    .foregroundColor(BurinColors.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(pointer.agent ?? pointer.runGraphPtr)
                        .font(.burin(BurinFontSize.micro, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    remoteSegmentStatus(remoteSegments[pointer.id] ?? .pending)
                }
            }
            .padding(.leading, BurinSpacing.lg)
            .padding(.vertical, BurinSpacing.xxs)
        }
    }

    @ViewBuilder
    private func remoteSegmentStatus(_ status: RemoteTimelineFetchStatus) -> some View {
        switch status {
        case .pending:
            Text("waiting for remote graph…")
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.secondary)
        case .fetching:
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text("fetching remote graph…")
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.secondary)
            }
        case .loaded(let remote):
            Text("Remote nodes: \(remote.nodes.count), \(remote.status ?? String(localized: "unknown"))")
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.secondary)
        case .failed(let message):
            Text("remote graph unavailable: \(message)")
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.red)
        }
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.body))
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(BurinSpacing.sm)
            .background(BurinColors.surfaceSubtle)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func handleNavigate(by delta: Int) {
        guard !rows.isEmpty else { return }
        let ids = rows.map(\.id)
        let currentIndex = ids.firstIndex(where: { $0 == selectedNodeID }) ?? -1
        let newIndex = max(0, min(ids.count - 1, currentIndex + delta))
        selectedNodeID = ids[newIndex]
    }

    private func handleEnter() {
        guard let id = selectedNodeID, let node = rows.first(where: { $0.id == id })?.node else { return }
        inspectingNode = node
    }

    private func select(_ id: String) {
        selectedNodeID = id
    }
}

private extension TriggerTimelineNodeKind {
    var displayName: String {
        switch self {
        case .run: return String(localized: "Run")
        case .trigger: return String(localized: "Trigger")
        case .predicate, .triggerPredicate: return String(localized: "Predicate")
        case .stage: return String(localized: "Stage")
        case .worker: return String(localized: "Worker")
        case .dispatch: return String(localized: "Dispatch")
        case .a2aHop: return String(localized: "A2A hop")
        case .handoff: return String(localized: "Handoff")
        case .workerEnqueue: return String(localized: "Enqueue")
        case .retry: return String(localized: "Retry")
        case .dlq: return String(localized: "DLQ")
        case .unknown: return String(localized: "Node")
        }
    }

    var iconName: String {
        switch self {
        case .run: return "play.circle.fill"
        case .trigger: return "bolt.horizontal.circle.fill"
        case .predicate, .triggerPredicate: return "questionmark.diamond.fill"
        case .stage: return "square.stack.3d.up.fill"
        case .worker: return "person.fill.checkmark"
        case .dispatch: return "paperplane.fill"
        case .a2aHop: return "arrow.left.arrow.right.circle.fill"
        case .handoff: return "arrow.triangle.branch"
        case .workerEnqueue: return "tray.and.arrow.down"
        case .retry: return "arrow.clockwise.circle.fill"
        case .dlq: return "exclamationmark.octagon.fill"
        case .unknown: return "circle.dashed"
        }
    }

    func iconTint(for node: TriggerTimelineNode) -> Color {
        switch self {
        case .dlq:
            return .red
        case .a2aHop, .handoff:
            return BurinColors.accent
        case .predicate, .triggerPredicate:
            switch node.outcome.lowercased() {
            case "true", "matched", "passed": return .green
            case "false", "skipped", "rejected": return .secondary
            default: return BurinColors.accent
            }
        case .retry:
            return .orange
        default:
            return statusColor(for: node.status)
        }
    }

    func statusColor(for status: String) -> Color {
        switch status.lowercased() {
        case "ok", "succeeded", "success", "completed", "dispatched", "matched", "true":
            return .green
        case "failed", "error", "panic", "rejected", "false":
            return .red
        case "timeout", "timed_out", "throttled", "rate_limited", "skipped":
            return .orange
        case "running", "pending", "received", "queued", "enqueued":
            return BurinColors.accent
        case "dlq":
            return .red
        default:
            return .secondary
        }
    }
}

private struct TriggerTimelineNodeInspector: View {
    let node: TriggerTimelineNode

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BurinSpacing.md) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: BurinSpacing.xs) {
                        Text(node.label.isEmpty ? node.id : node.label)
                            .font(.burin(BurinFontSize.headline, weight: .semibold))
                        Text(node.kind.displayName)
                            .font(.burin(BurinFontSize.body))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Text(node.status.uppercased())
                        .font(.burin(BurinFontSize.micro, weight: .semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(BurinColors.surfaceSubtle)
                        .clipShape(Capsule())
                }

                metricRow(label: String(localized: "Trace"), value: node.traceID)
                metricRow(label: String(localized: "Run"), value: node.runID)
                metricRow(label: String(localized: "Stage"), value: node.stageID)
                metricRow(label: String(localized: "Worker"), value: node.workerID)
                metricRow(label: String(localized: "Outcome"), value: node.outcome.isEmpty ? nil : node.outcome)
                if !node.displayTimestamp.isEmpty {
                    metricRow(label: String(localized: "When"), value: node.displayTimestamp)
                }

                Text("Metadata")
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                ScrollView(.horizontal) {
                    Text(node.rawJSONForInspection)
                        .font(.burin(BurinFontSize.body, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(BurinSpacing.sm)
                        .background(BurinColors.surfaceSubtle)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            .padding()
        }
        .frame(minWidth: 480, minHeight: 360)
    }

    @ViewBuilder
    private func metricRow(label: String, value: String?) -> some View {
        if let value, !value.isEmpty {
            HStack(alignment: .firstTextBaseline) {
                Text(label)
                    .font(.burin(BurinFontSize.micro, weight: .semibold))
                    .foregroundColor(.secondary)
                Text(value)
                    .font(.burin(BurinFontSize.body, design: .monospaced))
                    .textSelection(.enabled)
            }
        }
    }
}

#Preview {
    let nodes: [TriggerTimelineNode] = [
        TriggerTimelineNode(
            id: "trigger:1",
            label: "github:issue.opened",
            kind: .trigger,
            status: "received",
            outcome: "verified",
            traceID: "trace_abc",
            stageID: nil,
            nodeID: nil,
            workerID: nil,
            runID: "run_1",
            runPath: nil,
            occurredAtMs: 1_730_000_000_000,
            metadata: [:]
        ),
        TriggerTimelineNode(
            id: "predicate:1",
            label: "is_repo_active",
            kind: .triggerPredicate,
            status: "ok",
            outcome: "true",
            traceID: "trace_abc",
            stageID: nil,
            nodeID: nil,
            workerID: nil,
            runID: "run_1",
            runPath: nil,
            occurredAtMs: 1_730_000_000_500,
            metadata: ["model": .string("local-gemma4-26b")]
        ),
        TriggerTimelineNode(
            id: "dispatch:1",
            label: "summarize_issue",
            kind: .dispatch,
            status: "dispatched",
            outcome: "ok",
            traceID: "trace_abc",
            stageID: nil,
            nodeID: nil,
            workerID: "worker_1",
            runID: "run_1",
            runPath: nil,
            occurredAtMs: 1_730_000_001_000,
            metadata: [:]
        ),
        TriggerTimelineNode(
            id: "a2a:1",
            label: "remote-agent.classify",
            kind: .a2aHop,
            status: "running",
            outcome: "in_flight",
            traceID: "trace_abc",
            stageID: nil,
            nodeID: nil,
            workerID: nil,
            runID: "run_1",
            runPath: nil,
            occurredAtMs: 1_730_000_001_500,
            metadata: [
                "a2a.agent": .string("classifier@example"),
                "a2a.run_graph_ptr": .string("https://example/graph/abc")
            ]
        ),
        TriggerTimelineNode(
            id: "dlq:1",
            label: "summarize_issue",
            kind: .dlq,
            status: "dlq",
            outcome: "provider_5xx",
            traceID: "trace_abc",
            stageID: nil,
            nodeID: nil,
            workerID: nil,
            runID: "run_1",
            runPath: nil,
            occurredAtMs: 1_730_000_002_000,
            metadata: ["event_id": .string("evt_dlq")]
        )
    ]
    let edges: [TriggerTimelineEdge] = [
        TriggerTimelineEdge(fromID: "trigger:1", toID: "predicate:1", kind: .predicateGate, label: nil),
        TriggerTimelineEdge(fromID: "predicate:1", toID: "dispatch:1", kind: .triggerDispatch, label: nil),
        TriggerTimelineEdge(fromID: "dispatch:1", toID: "a2a:1", kind: .a2aDispatch, label: nil),
        TriggerTimelineEdge(fromID: "a2a:1", toID: "dlq:1", kind: .dlqMove, label: nil)
    ]
    return TriggerTimelineView(
        snapshot: TriggerTimelineSnapshot(
            traceID: "trace_abc",
            runID: "run_1",
            workflowID: "summarize_workflow",
            status: "failed",
            lastUpdatedAtMs: 1_730_000_002_500,
            nodes: nodes,
            edges: edges,
            remotePointers: [
                RemoteTimelinePointer(
                    nodeID: "a2a:1",
                    runGraphPtr: "https://example/graph/abc",
                    agent: "classifier@example"
                )
            ]
        ),
        remoteSegments: ["a2a:1:https://example/graph/abc": .pending],
        lastFetchedAt: Date(),
        onReplayDLQ: { _ in },
        onJumpToDLQ: { _ in }
    )
    .padding()
    .frame(width: 540, height: 520)
}
