//
//  ProjectSidebarDetailViews.swift
//  burin
//
//  Detail panes for the project sidebar's Runs and DLQ tabs, plus the
//  shared `titleBlock`/`metricBlock`/`jsonBlock` helpers. Extracted from
//  ProjectSidebarView.swift to keep that file under the file-length cap.
//

import BurinCore
import SwiftUI

struct WorkflowCenterSidebarView: View {
    @ObservedObject var store: HarnOrchestratorSidebarStore
    @ObservedObject var proposalStore: WorkflowProposalSidebarStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                summaryGrid

                if let lastError = store.lastError {
                    Text(lastError)
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(BurinColors.surfaceSubtle)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                WorkflowProposalSidebarView(store: proposalStore)

                workflowSection(title: String(localized: "Scheduled Workflows")) {
                    if store.triggers.isEmpty {
                        workflowEmptyText(String(localized: "No registered local triggers."))
                    } else {
                        ForEach(store.triggers) { trigger in
                            WorkflowTriggerCard(trigger: trigger)
                        }
                    }
                }

                workflowSection(title: String(localized: "Running and Recent")) {
                    if store.runs.isEmpty {
                        workflowEmptyText(String(localized: "Runs appear after a trigger dispatches."))
                    } else {
                        ForEach(store.runs.prefix(8)) { run in
                            WorkflowRunCard(run: run) {
                                Task { await store.replay(run: run) }
                            }
                        }
                    }
                }

                workflowSection(title: String(localized: "Blocked")) {
                    if store.dlqEntries.isEmpty && store.hitlRequests.isEmpty && store.handoffRequests.isEmpty {
                        workflowEmptyText(String(localized: "No approval blockers or dead-lettered events."))
                    } else {
                        ForEach(store.handoffRequests) { request in
                            WorkflowBlockedCard(
                                title: request.task.isEmpty ? request.title : request.task,
                                subtitle: request.title,
                                detail: request.id
                            )
                        }
                        ForEach(store.hitlRequests) { request in
                            WorkflowBlockedCard(
                                title: request.title,
                                subtitle: request.agentLabel,
                                detail: request.requestID
                            )
                        }
                        ForEach(store.dlqEntries) { entry in
                            WorkflowDlqCard(entry: entry) {
                                Task { await store.replay(entry: entry) }
                            } onDiscard: {
                                Task { await store.discard(entry: entry) }
                            }
                        }
                    }
                }

                workflowSection(title: String(localized: "Catchup")) {
                    if store.strandedEnvelopes.isEmpty {
                        workflowEmptyText(String(localized: "No missed trigger envelopes waiting for catchup."))
                    } else {
                        Button("Catch up missed triggers") {
                            Task { await store.catchUpStrandedEnvelopes() }
                        }
                        .buttonStyle(.burinPrimary)
                        .controlSize(.small)

                        ForEach(store.strandedEnvelopes) { envelope in
                            WorkflowStrandedEnvelopeCard(envelope: envelope)
                        }
                    }
                }

                workflowSection(title: String(localized: "Worker Queues")) {
                    if store.workerQueues.isEmpty {
                        workflowEmptyText(String(localized: "No worker queues have pending local jobs."))
                    } else {
                        ForEach(store.workerQueues) { queue in
                            WorkflowQueueCard(queue: queue)
                        }
                    }
                }
            }
            .padding()
        }
    }

    private var summaryGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
            workflowSummaryTile(label: String(localized: "Scheduled"), value: "\(store.triggers.count)")
            workflowSummaryTile(label: String(localized: "Running"), value: "\(runningCount)")
            workflowSummaryTile(label: String(localized: "Blocked"), value: "\(blockedCount)")
            workflowSummaryTile(label: String(localized: "Catchup"), value: "\(store.strandedEnvelopes.count)")
        }
    }

    private var runningCount: Int {
        store.triggers.reduce(0) { $0 + $1.inFlight }
    }

    private var blockedCount: Int {
        store.dlqEntries.count
            + store.hitlRequests.count
            + store.pendingHandoffCount
            + store.strandedEnvelopes.count
    }

    private func workflowSummaryTile(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.burin(BurinFontSize.micro, weight: .semibold))
                .foregroundColor(.secondary)
            Text(value)
                .font(.burin(BurinFontSize.title, weight: .semibold))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(BurinColors.surfaceSubtle)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func workflowSection<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.burin(BurinFontSize.body, weight: .semibold))
            content()
        }
    }

    private func workflowEmptyText(_ text: String) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.body))
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(BurinColors.surfaceSubtle)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct WorkflowTriggerCard: View {
    let trigger: HarnTriggerSummary

    var body: some View {
        workflowCard {
            HStack(alignment: .firstTextBaseline) {
                Text(trigger.id)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .lineLimit(1)
                Spacer()
                workflowStatusPill(trigger.inFlight > 0 ? "running" : trigger.state)
            }
            Text("\(trigger.provider), \(trigger.kind), \(trigger.handlerKind)")
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.secondary)
            Text("recv \(trigger.received), ok \(trigger.dispatched), failed \(trigger.failed), dlq \(trigger.dlq)")
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.secondary)
            Text("last trigger \(trigger.lastReceivedText)")
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.secondary)
        }
    }
}

private struct WorkflowRunCard: View {
    let run: HarnDispatchRun
    let onReplay: () -> Void

    var body: some View {
        workflowCard {
            HStack(alignment: .firstTextBaseline) {
                Text(run.triggerId)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                Spacer()
                workflowStatusPill(run.status)
            }
            Text(run.eventId)
                .font(.burin(BurinFontSize.micro, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text("attempt \(run.attempt.map(String.init) ?? "-"), \(run.timestampText)")
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.secondary)
            if let error = run.error {
                Text(error)
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.red)
            }
            Button("Replay", action: onReplay)
                .buttonStyle(.burinStandard)
                .controlSize(.small)
        }
    }
}

private struct WorkflowDlqCard: View {
    let entry: HarnDlqEntry
    let onReplay: () -> Void
    let onDiscard: () -> Void

    var body: some View {
        workflowCard {
            HStack(alignment: .firstTextBaseline) {
                Text(entry.triggerId)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                Spacer()
                workflowStatusPill("DLQ")
            }
            Text(entry.error)
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.secondary)
                .lineLimit(2)
            Text("event \(entry.eventId), \(entry.attemptCount)x, \(entry.timestampText)")
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.secondary)
            HStack(spacing: 8) {
                Button("Replay", action: onReplay)
                    .buttonStyle(.burinPrimary)
                    .controlSize(.small)
                Button("Drop", action: onDiscard)
                    .buttonStyle(.burinStandard)
                    .controlSize(.small)
            }
        }
    }
}

private struct WorkflowBlockedCard: View {
    let title: String
    let subtitle: String
    let detail: String

    var body: some View {
        workflowCard {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                Spacer()
                workflowStatusPill("blocked")
            }
            Text(subtitle)
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.secondary)
            Text(detail)
                .font(.burin(BurinFontSize.micro, design: .monospaced))
                .foregroundColor(.secondary)
        }
    }
}

private struct WorkflowStrandedEnvelopeCard: View {
    let envelope: HarnStrandedEnvelope

    var body: some View {
        workflowCard {
            HStack(alignment: .firstTextBaseline) {
                Text(envelope.triggerId ?? envelope.eventId)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                Spacer()
                workflowStatusPill("catchup")
            }
            Text("\(envelope.provider), \(envelope.kind)")
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.secondary)
            Text("event \(envelope.eventId), received \(envelope.timestampText)")
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.secondary)
        }
    }
}

private struct WorkflowQueueCard: View {
    let queue: HarnWorkerQueueSummary

    var body: some View {
        workflowCard {
            HStack(alignment: .firstTextBaseline) {
                Text(queue.queue)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                Spacer()
                workflowStatusPill(queue.inFlight > 0 ? "running" : "queued")
            }
            Text("ready \(queue.ready), in flight \(queue.inFlight)")
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.secondary)
        }
    }
}

private func workflowCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 5) {
        content()
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(10)
    .background(BurinColors.surfaceSubtle)
    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
}

private func workflowStatusPill(_ status: String) -> some View {
    Text(status)
        .font(.burin(BurinFontSize.micro, weight: .semibold))
        .foregroundColor(.white)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(workflowStatusColor(status))
        .clipShape(Capsule(style: .continuous))
}

private func workflowStatusColor(_ status: String) -> Color {
    switch status.lowercased() {
    case "running", "active", "dispatched", "queued":
        return BurinColors.accent
    case "succeeded", "success", "completed":
        return .green
    case "blocked", "catchup", "dlq":
        return .orange
    case "failed", "error", "cancelled", "canceled":
        return .red
    default:
        return .gray
    }
}

struct ProjectSidebarRunDetailView: View {
    let run: HarnDispatchRun
    @ObservedObject var store: HarnOrchestratorSidebarStore
    let onReplay: () -> Void
    var onJumpToDLQ: ((String) -> Void)?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                projectSidebarTitleBlock(title: run.triggerId, subtitle: run.status.capitalized)

                projectSidebarMetricBlock(label: String(localized: "Event"), value: run.eventId)
                projectSidebarMetricBlock(label: String(localized: "Timestamp"), value: run.timestampText)
                projectSidebarMetricBlock(label: String(localized: "Kind"), value: run.kind)
                projectSidebarMetricBlock(label: String(localized: "Attempt"), value: run.attempt.map(String.init) ?? "-")
                projectSidebarMetricBlock(label: String(localized: "Replay of"), value: run.replayOfEventId ?? "-")
                if let error = run.error {
                    projectSidebarMetricBlock(label: String(localized: "Error"), value: error)
                }
                if let resultSummary = run.resultSummary {
                    projectSidebarMetricBlock(label: String(localized: "Result"), value: resultSummary)
                }

                Button("Replay event", action: onReplay)
                    .buttonStyle(.burinPrimary)
                    .controlSize(.small)

                triggerTimelineSection

                Text("Trace spans")
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                spanSection

                if let evidence = store.selectedRunEvidence {
                    executionEvidenceSection(evidence)
                }

                Text("Raw event")
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                projectSidebarJSONBlock(run.rawJSON)
            }
            .padding()
        }
        .task(id: "\(run.eventId)::\(store.spanCacheGeneration)") {
            await store.ensureSpansLoaded(for: run)
        }
        .task(id: "timeline::\(run.eventId)") {
            store.startTriggerTimeline(for: run)
        }
        .onDisappear {
            store.stopTriggerTimeline()
        }
    }

    @ViewBuilder
    private func executionEvidenceSection(_ evidence: HarnExecutionEvidenceRecord) -> some View {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            Text("Execution evidence")
                .font(.burin(BurinFontSize.body, weight: .semibold))
            if let executionID = evidence.executionId {
                projectSidebarMetricBlock(label: String(localized: "Execution"), value: executionID)
            }
            if let recording = evidence.flightRecording {
                projectSidebarMetricBlock(
                    label: String(localized: "Flight recorder"),
                    value: "\(recording.retainedEvents) events retained, \(recording.droppedEvents) dropped"
                )
            }
            ForEach(Array(evidence.gaps.enumerated()), id: \.offset) { _, gap in
                projectSidebarMetricBlock(
                    label: String(localized: "Evidence gap, \(gap.component)"),
                    value: "\(gap.code): \(gap.message)"
                )
            }
        }
    }

    @ViewBuilder
    private var triggerTimelineSection: some View {
        switch store.triggerTimelineState {
        case .idle, .loading:
            HStack(spacing: BurinSpacing.sm) {
                ProgressView()
                    .controlSize(.small)
                Text("Loading trigger timeline…")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
            }
            .padding(BurinSpacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(BurinColors.surfaceSubtle)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        case .loaded(let snapshot, let lastFetchedAt):
            TriggerTimelineView(
                snapshot: snapshot,
                remoteSegments: store.triggerTimelineRemoteSegments,
                lastFetchedAt: lastFetchedAt,
                onReplayDLQ: { node in
                    let eventID = node.dlqEventID ?? run.eventId
                    Task { await store.replay(eventID: eventID) }
                },
                onJumpToDLQ: { node in
                    if let dlqEventID = node.dlqEventID,
                       let entry = store.dlqEntries.first(where: { $0.eventId == dlqEventID }) {
                        store.selectedDlqEntryID = entry.id
                    }
                    onJumpToDLQ?(node.dlqEventID ?? run.eventId)
                }
            )
        case .empty(let message), .failed(let message):
            Text(message)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(BurinSpacing.sm)
                .background(BurinColors.surfaceSubtle)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    @ViewBuilder
    private var spanSection: some View {
        switch store.selectedRunSpanState {
        case .idle:
            HStack(spacing: BurinSpacing.sm) {
                ProgressView()
                    .controlSize(.small)
                Text("Loading execution evidence…")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
            }
            .padding(BurinSpacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(BurinColors.surfaceSubtle)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        case .loadingSpans:
            HStack(spacing: BurinSpacing.sm) {
                ProgressView()
                    .controlSize(.small)
                Text("Loading waterfall…")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
            }
            .padding(BurinSpacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(BurinColors.surfaceSubtle)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        case .loaded:
            OtelWaterfallView(spans: store.selectedRunSpans)
        case .empty(let message), .failed(let message):
            Text(message)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(BurinSpacing.sm)
                .background(BurinColors.surfaceSubtle)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}

@ViewBuilder
func projectSidebarTitleBlock(title: String, subtitle: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
        Text(title)
            .font(.burin(BurinFontSize.headline, weight: .semibold))
        Text(subtitle)
            .font(.burin(BurinFontSize.body))
            .foregroundColor(.secondary)
    }
}

@ViewBuilder
func projectSidebarMetricBlock(label: String, value: String) -> some View {
    VStack(alignment: .leading, spacing: 2) {
        Text(label)
            .font(.burin(BurinFontSize.micro, weight: .semibold))
            .foregroundColor(.secondary)
        Text(value)
            .font(.burin(BurinFontSize.body))
            .textSelection(.enabled)
    }
}

@ViewBuilder
func projectSidebarJSONBlock(_ text: String) -> some View {
    ScrollView(.horizontal) {
        Text(text)
            .font(.burin(BurinFontSize.body, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            .padding(10)
            .background(BurinColors.surfaceSubtle)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
