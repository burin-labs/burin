//
//  TranscriptView.swift
//  BurinApp
//
//  Shared transcript scaffolding for Agent mode and the IDE pair-programming
//  chat panel. Mode-specific rows are injected by view-builder slots; the
//  transcript timeline, tool-call grouping, trace/progress placement, and
//  auto-scroll behavior live here.
//

import BurinCore
import SwiftUI

struct TranscriptView<
    WelcomeContent: View,
    MessageContent: View,
    ToolCallGroupContent: View,
    CompositionContent: View,
    SupervisionContent: View,
    HandoffContent: View,
    SuspensionContent: View,
    ChannelEmitContent: View,
    ChannelMatchContent: View,
    DrainDecisionContent: View,
    ProjectionContent: View,
    CompactionContent: View,
    ReminderContent: View,
    ProgressContent: View,
    ActivityContent: View
>: View {
    @ObservedObject var transcript: TranscriptStore
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @AppStorage(BurinAccessibilityDefaultsKey.reduceMotion) private var reduceMotionOverride = false
    @AppStorage(BurinAccessibilityDefaultsKey.screenReaderAgentOutput) private var screenReaderAgentOutput = false
    @AppStorage(ConversationManager.debugModeDefaultsKey) private var debugMode = false
    @ObservedObject private var densityStore: TranscriptDensityStore
    @ObservedObject private var toolCallExpansion: ToolCallExpansionStore
    @Namespace private var accessibilityRotorNamespace
    /// Held without observing it: only the jump button redraws when it changes.
    @State private var follower = TranscriptScrollFollower()

    /// A fixed level for previews and tests; `nil` follows the reader's store.
    private let densityOverride: TranscriptDensity?
    let entries: [ChatEntry]
    let isProcessing: Bool
    let pipelineTrace: PipelineTrace?
    let showsActivityWhileProcessing: Bool
    let showsWelcome: Bool
    let rowSpacing: CGFloat
    let contentPadding: EdgeInsets
    let includeEntry: (ChatEntry) -> Bool
    let onTurnCompleted: (() -> Void)?
    /// The live text of a reply still arriving, observed by that reply's row.
    let streamingMessage: (UUID) -> StreamingMessage?
    let welcomeContent: () -> WelcomeContent
    let messageContent: (ChatEntry) -> MessageContent
    let toolCallGroupContent: ([String], Bool) -> ToolCallGroupContent
    let compositionRunContent: (CompositionRunEntry) -> CompositionContent
    let supervisionEventContent: (SupervisionEventEntry) -> SupervisionContent
    let handoffEventContent: (HandoffEventEntry) -> HandoffContent
    let subagentSuspensionContent: (SubagentSuspensionEntry) -> SuspensionContent
    let channelEmitContent: (ChannelEmitEntry) -> ChannelEmitContent
    let channelMatchContent: (ChannelMatchEntry) -> ChannelMatchContent
    let drainDecisionContent: (DrainDecisionEntry) -> DrainDecisionContent
    let projectionContent: (TranscriptProjectionEntry) -> ProjectionContent
    let compactionContent: (TranscriptCompactionEntry) -> CompactionContent
    let reminderContent: (ReminderEntry) -> ReminderContent
    let progressContent: () -> ProgressContent
    let activityContent: (PipelineTrace) -> ActivityContent

    // swiftlint:disable:next function_default_parameter_at_end
    init(
        transcript: TranscriptStore,
        entries: [ChatEntry],
        isProcessing: Bool,
        pipelineTrace: PipelineTrace?,
        showsActivityWhileProcessing: Bool = true,
        showsWelcome: Bool,
        rowSpacing: CGFloat = 10,
        contentPadding: EdgeInsets = EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12),
        debugModeDefaults: UserDefaults = .standard,
        density: TranscriptDensity? = nil,
        densityStore: TranscriptDensityStore = .shared,
        toolCallExpansion: ToolCallExpansionStore? = nil,
        includeEntry: @escaping (ChatEntry) -> Bool = { _ in true },
        onTurnCompleted: (() -> Void)? = nil,
        streamingMessage: @escaping (UUID) -> StreamingMessage? = { _ in nil },
        @ViewBuilder welcomeContent: @escaping () -> WelcomeContent,
        @ViewBuilder messageContent: @escaping (ChatEntry) -> MessageContent,
        @ViewBuilder toolCallGroupContent: @escaping ([String], Bool) -> ToolCallGroupContent,
        @ViewBuilder compositionRunContent: @escaping (CompositionRunEntry) -> CompositionContent,
        @ViewBuilder supervisionEventContent: @escaping (SupervisionEventEntry) -> SupervisionContent,
        @ViewBuilder handoffEventContent: @escaping (HandoffEventEntry) -> HandoffContent,
        @ViewBuilder subagentSuspensionContent: @escaping (SubagentSuspensionEntry) -> SuspensionContent,
        @ViewBuilder channelEmitContent: @escaping (ChannelEmitEntry) -> ChannelEmitContent,
        @ViewBuilder channelMatchContent: @escaping (ChannelMatchEntry) -> ChannelMatchContent,
        @ViewBuilder drainDecisionContent: @escaping (DrainDecisionEntry) -> DrainDecisionContent,
        @ViewBuilder projectionContent: @escaping (TranscriptProjectionEntry) -> ProjectionContent,
        @ViewBuilder compactionContent: @escaping (TranscriptCompactionEntry) -> CompactionContent,
        @ViewBuilder reminderContent: @escaping (ReminderEntry) -> ReminderContent,
        @ViewBuilder progressContent: @escaping () -> ProgressContent,
        @ViewBuilder activityContent: @escaping (PipelineTrace) -> ActivityContent
    ) {
        self.transcript = transcript
        self.entries = entries
        self.isProcessing = isProcessing
        self.pipelineTrace = pipelineTrace
        self.showsActivityWhileProcessing = showsActivityWhileProcessing
        self.showsWelcome = showsWelcome
        self.rowSpacing = rowSpacing
        self.contentPadding = contentPadding
        _debugMode = AppStorage(
            wrappedValue: false,
            ConversationManager.debugModeDefaultsKey,
            store: debugModeDefaults
        )
        self.densityOverride = density
        self.densityStore = densityStore
        self.toolCallExpansion = toolCallExpansion ?? ToolCallExpansionStore()
        self.includeEntry = includeEntry
        self.onTurnCompleted = onTurnCompleted
        self.streamingMessage = streamingMessage
        self.welcomeContent = welcomeContent
        self.messageContent = messageContent
        self.toolCallGroupContent = toolCallGroupContent
        self.compositionRunContent = compositionRunContent
        self.supervisionEventContent = supervisionEventContent
        self.handoffEventContent = handoffEventContent
        self.subagentSuspensionContent = subagentSuspensionContent
        self.channelEmitContent = channelEmitContent
        self.channelMatchContent = channelMatchContent
        self.drainDecisionContent = drainDecisionContent
        self.projectionContent = projectionContent
        self.compactionContent = compactionContent
        self.reminderContent = reminderContent
        self.progressContent = progressContent
        self.activityContent = activityContent
    }

    var body: some View {
        let items = displayItems
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if showsWelcome && items.isEmpty {
                        welcomeContent()
                    }

                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        TranscriptRow(
                            id: item.id,
                            topPadding: index == 0 ? 0 : gap(after: items[index - 1], before: item),
                            rotorNamespace: accessibilityRotorNamespace,
                            reduceMotion: reduceMotionEnabled,
                            content: { itemView(item) }
                        )
                        .padding(.bottom, index == items.count - 1 ? contentPadding.bottom : 0)
                    }
                }
                .padding(.top, contentPadding.top)
                .padding(.leading, contentPadding.leading)
                .padding(.trailing, contentPadding.trailing)
                .padding(.bottom, items.isEmpty ? contentPadding.bottom : 0)
                .background(TranscriptScrollProbe(follower: follower, newestID: items.last?.id, proxy: proxy))
            }
            .overlay(alignment: .bottom) {
                JumpToLatestButton(follower: follower)
            }
            .onChange(of: latestOwnMessageID) {
                follower.follow()
            }
            .onChange(of: transcriptAccessibilitySnapshot) { oldValue, newValue in
                guard let oldValue, let newValue,
                      let message = TranscriptAccessibilityAnnouncements.message(from: oldValue, to: newValue)
                else { return }
                announceForScreenReader(message)
            }
            .onReceive(NotificationCenter.default.publisher(for: .agentTurnCompleted)) { _ in
                onTurnCompleted?()
                announceForScreenReader(TranscriptAccessibilityAnnouncements.turnCompletedMessage)
            }
            .accessibilityRotor("Agent timeline") {
                ForEach(accessibilityRotorItems(for: items)) { item in
                    AccessibilityRotorEntry(
                        Text(item.label),
                        id: item.id,
                        in: accessibilityRotorNamespace,
                        prepare: { follower.jump(to: item.id, using: proxy) }
                    )
                }
            }
        }
    }

    /// Consecutive tool calls sit flush so a run of them reads as one stream;
    /// every other pair of blocks keeps the panel's row spacing.
    private func gap(after previous: TranscriptDisplayItem, before item: TranscriptDisplayItem) -> CGFloat {
        if case .toolCallGroup = previous.kind, case .toolCallGroup = item.kind { return 0 }
        return rowSpacing
    }

    @ViewBuilder
    private func itemView(_ item: TranscriptDisplayItem) -> some View {
        switch item.kind {
        case .entry(let entry):
            if let message = streamingMessage(entry.id) {
                StreamingEntryRow(
                    message: message,
                    entry: entry,
                    onText: screenReaderAgentOutput ? { announceForScreenReader("Agent added transcript output.") } : nil,
                    content: messageContent
                )
            } else {
                messageContent(entry)
            }
        case .toolCallGroup(_, let ids, let forcesDetail):
            toolCallGroupContent(ids, forcesDetail)
        case .compositionRun(let run):
            compositionRunContent(run)
        case .supervisionEvent(let event):
            supervisionEventContent(event)
        case .handoffEvent(let event):
            handoffEventContent(event)
        case .subagentSuspension(let entry):
            subagentSuspensionContent(entry)
        case .channelEmit(let entry):
            channelEmitContent(entry)
        case .channelMatch(let entry):
            channelMatchContent(entry)
        case .drainDecision(let entry):
            drainDecisionContent(entry)
        case .transcriptProjection(let entry):
            projectionContent(entry)
        case .transcriptCompaction(let entry):
            compactionContent(entry)
        case .reminder(let reminder):
            reminderContent(reminder)
        case .progress:
            progressContent()
        case .activity(let trace):
            activityContent(trace)
        }
    }

    /// The level in force: a fixed override, else the reader's store.
    var density: TranscriptDensity {
        densityOverride ?? densityStore.density
    }

    /// Density decides what is on the timeline (a hidden notice is removed
    /// before grouping, so it cannot break a run it is not part of) and how the
    /// survivors fold. Both rules belong to `TranscriptDensityProjection`; this
    /// view only merges its three streams into time order and draws the blocks.
    private var displayItems: [TranscriptDisplayItem] {
        ConversationRenderDiagnostics.record(.transcript)
        let density = self.density
        let slots = mergedTimeline(density: density)
        var items: [TranscriptDisplayItem] = TranscriptDensityProjection
            .project(
                slots,
                density: density,
                pinnedToolCallIDs: toolCallExpansion.pinnedToolCallIds
            )
            .map { block in
                switch block {
                case .other(let item):
                    return item
                case .toolGroup(_, let toolCalls):
                    return toolGroupItem(
                        toolCalls,
                        forcesDetail: toolCalls.count == 1 && density.forcesToolDetail
                    )
                }
            }

        if let pipelineTrace,
           !pipelineTrace.steps.isEmpty,
           showsActivityWhileProcessing || !isProcessing {
            let anchorTime = items.last?.timestamp ?? Date()
            items.append(TranscriptDisplayItem(
                id: "activity",
                timestamp: anchorTime.addingTimeInterval(0.000_1),
                kind: .activity(pipelineTrace)
            ))
        }

        if isProcessing {
            let anchorTime = items.last?.timestamp ?? Date()
            items.append(TranscriptDisplayItem(
                id: "progress",
                timestamp: anchorTime.addingTimeInterval(0.000_1),
                kind: .progress
            ))
        }

        return items
    }

    /// Chat entries, non-chat timeline events, and individual tool calls in the
    /// order they happened. Ties resolve tool calls first, then events, then the
    /// entry, so a message stamped at the same instant as the call that
    /// preceded it still reads after that call.
    private func mergedTimeline(
        density: TranscriptDensity
    ) -> [TranscriptDensityProjection.Slot<TranscriptDisplayItem>] {
        var ordered: [TimelinePosition] = []

        for case .toolCall(let call) in transcript.entries where call.lifecycle != .parseAborted {
            ordered.append(TimelinePosition(call.startedAt, rank: 0, order: ordered.count, slot: .toolCall(call)))
        }
        for item in buildTimelineEventItems() {
            ordered.append(TimelinePosition(item.timestamp, rank: 1, order: ordered.count, slot: .other(item)))
        }
        for entry in entries where includeEntry(entry) && entry.isVisible(at: density) {
            let item = TranscriptDisplayItem(
                id: "entry-\(entry.id.uuidString)",
                timestamp: entry.timestamp,
                kind: .entry(entry)
            )
            ordered.append(TimelinePosition(entry.timestamp, rank: 2, order: ordered.count, slot: .other(item)))
        }

        return ordered.sorted { $0 < $1 }.map(\.slot)
    }

    /// Sort key for the merged timeline: time, then source rank, then
    /// insertion order so equal-time rows keep a stable sequence.
    private struct TimelinePosition: Comparable {
        let timestamp: Date
        let rank: Int
        let order: Int
        let slot: TranscriptDensityProjection.Slot<TranscriptDisplayItem>

        init(
            _ timestamp: Date,
            rank: Int,
            order: Int,
            slot: TranscriptDensityProjection.Slot<TranscriptDisplayItem>
        ) {
            self.timestamp = timestamp
            self.rank = rank
            self.order = order
            self.slot = slot
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.timestamp, lhs.rank, lhs.order) < (rhs.timestamp, rhs.rank, rhs.order)
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.timestamp, lhs.rank, lhs.order) == (rhs.timestamp, rhs.rank, rhs.order)
        }
    }

    /// The first member's id is the group's identity, matching
    /// `AgentToolCallGroupView`'s expansion key.
    private func toolGroupItem(
        _ toolCalls: [ToolCallEntry],
        forcesDetail: Bool
    ) -> TranscriptDisplayItem {
        let groupId = toolCalls[0].id
        return TranscriptDisplayItem(
            id: "tool-group-\(groupId)",
            timestamp: toolCalls[0].startedAt,
            kind: .toolCallGroup(
                groupId: groupId,
                ids: toolCalls.map(\.id),
                forcesDetail: forcesDetail
            )
        )
    }

    /// Pull non-chat timeline events out of the transcript store and
    /// key them by their `createdAt`. Renderers see supervision and
    /// handoff rows interleaved with chat entries / tool-call groups in
    /// the order they actually happened.
    private func buildTimelineEventItems() -> [TranscriptDisplayItem] {
        var items: [TranscriptDisplayItem] = []
        for case .supervisionEvent(let event) in transcript.entries {
            items.append(TranscriptDisplayItem(
                id: "sup-\(event.id.uuidString)",
                timestamp: event.createdAt,
                kind: .supervisionEvent(event)
            ))
        }
        for case .compositionRun(let run) in transcript.entries {
            items.append(TranscriptDisplayItem(
                id: "composition-\(run.runID)",
                timestamp: run.createdAt,
                kind: .compositionRun(run)
            ))
        }
        for case .handoffEvent(let event) in transcript.entries {
            items.append(TranscriptDisplayItem(
                id: "handoff-\(event.handoff.id)",
                timestamp: event.createdAt,
                kind: .handoffEvent(event)
            ))
        }
        for case .subagentSuspension(let entry) in transcript.entries {
            items.append(TranscriptDisplayItem(
                id: "subagent-suspension-\(entry.handle)",
                timestamp: entry.createdAt,
                kind: .subagentSuspension(entry)
            ))
        }
        for case .channelEmit(let entry) in transcript.entries {
            items.append(TranscriptDisplayItem(
                id: "channel-emit-\(entry.eventId)",
                timestamp: entry.createdAt,
                kind: .channelEmit(entry)
            ))
        }
        for case .channelMatch(let entry) in transcript.entries {
            items.append(TranscriptDisplayItem(
                id: "channel-match-\(entry.eventId)-\(entry.triggerId)-\(entry.bindingKey)",
                timestamp: entry.createdAt,
                kind: .channelMatch(entry)
            ))
        }
        for case .drainDecision(let entry) in transcript.entries {
            items.append(TranscriptDisplayItem(
                id: "drain-decision-\(entry.pipelineId)-\(entry.itemId)-\(entry.decidedAtTurn)",
                timestamp: entry.createdAt,
                kind: .drainDecision(entry)
            ))
        }
        for case .transcriptProjection(let entry) in transcript.entries {
            items.append(TranscriptDisplayItem(
                id: "transcript-projection-\(entry.id.uuidString)",
                timestamp: entry.createdAt,
                kind: .transcriptProjection(entry)
            ))
        }
        for case .transcriptCompaction(let entry) in transcript.entries {
            items.append(TranscriptDisplayItem(
                id: "transcript-compaction-\(entry.id.uuidString)",
                timestamp: entry.createdAt,
                kind: .transcriptCompaction(entry)
            ))
        }
        let showsAgentFacingReminders = showsReminders(at: density)
        for case .reminder(let reminder) in transcript.entries
        where showsAgentFacingReminders || ScopeAlertReminderContext.isScopeAlert(reminder) {
            items.append(TranscriptDisplayItem(
                id: "reminder-\(reminder.id)",
                timestamp: reminder.createdAt,
                kind: .reminder(reminder)
            ))
        }
        return items.sorted { $0.timestamp < $1.timestamp }
    }

    /// The last message the reader sent here. It changes when they send one or
    /// open another chat, and both should show the end of the conversation.
    private var latestOwnMessageID: UUID? {
        entries.last { $0.kind == .userMessage && $0.origin == .ideUser }?.id
    }

    private var reduceMotionEnabled: Bool {
        systemReduceMotion || reduceMotionOverride
    }

    /// Counts every message's text, so it exists only while someone listens.
    private var transcriptAccessibilitySnapshot: TranscriptAccessibilitySnapshot? {
        guard screenReaderAgentOutput else { return nil }
        return TranscriptAccessibilitySnapshot(
            textEntryCount: entries.filter(\.isAgentTextForAccessibility).count,
            textLength: entries.reduce(0) { total, entry in
                guard entry.isAgentTextForAccessibility else { return total }
                return total + entry.text.count
            },
            activitySignature: transcript.entries.compactMap(\.accessibilityActivitySignature),
            isProcessing: isProcessing
        )
    }

    private func announceForScreenReader(_ message: String) {
        guard screenReaderAgentOutput else { return }
        BurinAccessibilityAnnouncementCenter.announce(message)
    }

    private func accessibilityRotorItems(for items: [TranscriptDisplayItem]) -> [TranscriptAccessibilityRotorItem] {
        items.map { item in
            TranscriptAccessibilityRotorItem(
                id: item.id,
                label: accessibilityRotorLabel(for: item)
            )
        }
    }

    private func accessibilityRotorLabel(for item: TranscriptDisplayItem) -> String {
        switch item.kind {
        case .entry(let entry):
            return rotorLabel(prefix: entry.accessibilityRoleLabel, detail: entry.text)
        case .toolCallGroup(_, let ids, _):
            return ids.count == 1 ? "Tool call" : "\(ids.count) tool calls"
        case .compositionRun:
            return "Composition run"
        case .supervisionEvent:
            return "Supervision event"
        case .handoffEvent:
            return "Agent handoff"
        case .subagentSuspension:
            return "Paused subagent"
        case .channelEmit:
            return "Channel event"
        case .channelMatch:
            return "Channel match"
        case .drainDecision:
            return "Drain decision"
        case .transcriptProjection:
            return "Transcript projection"
        case .transcriptCompaction:
            return "Transcript compaction"
        case .reminder:
            return "Reminder"
        case .progress:
            return "Agent progress"
        case .activity:
            return "Pipeline activity"
        }
    }

    private func rotorLabel(prefix: String, detail: String) -> String {
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return prefix }
        let preview = String(trimmed.prefix(80))
        return "\(prefix): \(preview)"
    }

    /// Reminders are text Harn injects into the model's context, written for
    /// the agent rather than the reader. They are diagnostic: shown only at the
    /// audit density or with Debug mode on, never in the default transcript.
    private func showsReminders(at density: TranscriptDensity) -> Bool {
        debugMode || TranscriptNoticeClass.diagnostic.isVisible(at: density)
    }
}

/// One block of the timeline. The list makes a row for every message each time it
/// redraws. The stack makes a row always exactly one view, so the list can count
/// rows without building them and builds only those on screen. A block that
/// draws nothing leaves the stack empty, without a gap.
private struct TranscriptRow<Content: View>: View {
    let id: String
    let topPadding: CGFloat
    let rotorNamespace: Namespace.ID
    let reduceMotion: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
                .padding(.top, topPadding)
        }
        .accessibilityRotorEntry(id: id, in: rotorNamespace)
        .transition(reduceMotion ? .identity : .opacity.animation(BurinMotion.standard))
    }
}

/// A reply that is still arriving. It observes its own text, so a new chunk
/// redraws this row and not the timeline around it.
private struct StreamingEntryRow<Content: View>: View {
    @ObservedObject var message: StreamingMessage
    let entry: ChatEntry
    let onText: (() -> Void)?
    let content: (ChatEntry) -> Content

    var body: some View {
        content(current)
            .onChange(of: message.text) { if entry.isStreaming { onText?() } }
    }

    private var current: ChatEntry {
        var current = entry
        if entry.isStreaming { current.text = message.text }
        return current
    }
}

private struct TranscriptDisplayItem: Identifiable {
    enum Kind {
        case entry(ChatEntry)
        case toolCallGroup(groupId: String, ids: [String], forcesDetail: Bool)
        case compositionRun(CompositionRunEntry)
        case supervisionEvent(SupervisionEventEntry)
        case handoffEvent(HandoffEventEntry)
        case subagentSuspension(SubagentSuspensionEntry)
        case channelEmit(ChannelEmitEntry)
        case channelMatch(ChannelMatchEntry)
        case drainDecision(DrainDecisionEntry)
        case transcriptProjection(TranscriptProjectionEntry)
        case transcriptCompaction(TranscriptCompactionEntry)
        case reminder(ReminderEntry)
        case progress
        case activity(PipelineTrace)
    }

    let id: String
    let timestamp: Date
    let kind: Kind
}

private struct TranscriptAccessibilityRotorItem: Identifiable {
    let id: String
    let label: String
}

private extension ChatEntry {
    /// Density governs notices only. Everything else the transcript says is
    /// there because someone asked for it.
    func isVisible(at density: TranscriptDensity) -> Bool {
        notice?.isVisible(at: density) ?? true
    }

    var isAgentTextForAccessibility: Bool {
        switch kind {
        case .userMessage, .toolCall, .artifact:
            return false
        case .assistantText, .plannerQuestion, .plannerPlan, .thinkingStep,
             .subAgentActivity, .explorationResult, .pipelinePhase:
            return true
        }
    }

    var accessibilityRoleLabel: String {
        switch kind {
        case .userMessage:
            return "User message"
        case .assistantText:
            return isPlanPhase ? "Plan response" : "Assistant response"
        case .plannerQuestion:
            return "Planner question"
        case .plannerPlan:
            return "Planner plan"
        case .toolCall:
            return "Tool call"
        case .thinkingStep:
            return "Thinking step"
        case .subAgentActivity:
            return "Subagent activity"
        case .explorationResult:
            return "Exploration result"
        case .pipelinePhase:
            return "Pipeline phase"
        case .artifact:
            return "Artifact"
        }
    }
}

private extension TranscriptEntry {
    var accessibilityActivitySignature: String? {
        switch self {
        case .userMessage, .assistantText, .thinking, .reminder, .artifact:
            return nil
        case .toolCall(let entry):
            return [
                "tool",
                entry.id,
                entry.lifecycle.rawValue,
                "\(entry.rawInputPartial?.count ?? 0)",
                entry.rawInput == nil ? "input-pending" : "input-ready",
                entry.rawOutput == nil ? "output-pending" : "output-ready",
                entry.error == nil ? "no-error" : "error",
                entry.command?.status ?? "no-command"
            ].joined(separator: ":")
        case .compositionRun(let entry):
            return [
                "composition",
                entry.runID,
                entry.status.rawValue,
                "\(entry.stdout?.count ?? 0)",
                "\(entry.stderr?.count ?? 0)",
                "\(entry.children.count)",
                entry.result == nil ? "result-pending" : "result-ready",
                entry.error == nil ? "no-error" : "error"
            ].joined(separator: ":")
        case .subagentSuspension(let entry):
            return [
                "subagent",
                entry.handle,
                entry.state.rawValue,
                entry.status ?? "no-status"
            ].joined(separator: ":")
        case .supervisionEvent, .handoffEvent, .channelEmit, .channelMatch,
             .drainDecision, .transcriptProjection, .transcriptCompaction:
            return id
        }
    }
}
