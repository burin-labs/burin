//
//  ChatMessageViews.swift
//  burin
//
//  Reusable chat message rendering views: user messages, assistant text,
//  tool calls, thinking steps, branch navigation, and welcome screen.
//

import SwiftUI
import BurinCore

// MARK: - Agent Progress View

/// The one in-progress line while a turn runs: what is happening and for how
/// long. Stopping lives in the composer's Stop button only, so this row carries
/// no second stop control.
struct AgentProgressView: View {
    let progress: AgentProgress?

    var body: some View {
        HStack(alignment: .center, spacing: BurinSpacing.sm) {
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.7)
                .frame(width: 14, height: 14, alignment: .center)

            Text(primaryStatusText)
                .font(AgentTypography.font(11, minimum: 10))
                .foregroundColor(.secondary)
                .lineLimit(1)

            Spacer(minLength: 8)

            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(ElapsedTime.compact(seconds: elapsedSeconds(at: context.date)))
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.secondary.opacity(0.75))
            }
        }
        .padding(.horizontal, BurinSpacing.sm)
        .padding(.vertical, BurinSpacing.xs)
        .accessibilityElement(children: .combine)
    }

    private var primaryStatusText: String {
        progress?.description ?? "Thinking…"
    }

    private func elapsedSeconds(at date: Date) -> Int {
        guard let start = progress?.startTime else { return 0 }
        return max(0, Int(date.timeIntervalSince(start)))
    }
}

// MARK: - Chat Entry View

struct ChatEntryView: View {
    let entry: ChatEntry
    var branchInfo: (current: Int, total: Int) = (1, 1)
    var projectRoot: String = ""
    var onRollback: ((UUID) -> Void)?
    var onRetry: (() -> Void)?
    /// Only the newest message: a later one has moved the chat on.
    var canRetryUnsent = false
    var onSwitchBranch: ((Int) -> Void)?
    var onStartSideChat: (() -> Void)?
    var onReplacePendingInject: ((UUID, String) -> Void)?
    var onRevokePendingInject: ((UUID) -> Void)?
    var onPreviewTurnRewind: ((UUID) -> Void)?
    var pendingPlannerQuestionID: UUID?
    var plannerActionsAllowed = true
    var onSubmitPlannerAnswer: ((UUID, String) -> Void)?
    var onSkipPlannerQuestion: ((UUID) -> Void)?
    var onApprovePlannerPlan: ((UUID) -> Void)?
    var onAskPlannerPlanChanges: ((UUID, String) -> Void)?
    var onDiscardPlannerPlan: ((UUID) -> Void)?

    @ViewBuilder
    private var sideChatAction: some View {
        if let onStartSideChat {
            // menu-item-ok: context-menu item.
            Button("Open agent pane from here", action: onStartSideChat)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if entry.isInternalStep {
                InternalStepView(entry: entry)
                    .contextMenu {
                        sideChatAction
                    }
            } else {
                switch entry.kind {
                case .userMessage:
                    UserMessageView(
                        text: entry.displayText ?? entry.text,
                        entryId: entry.id,
                        injectState: entry.injectState,
                        isUnsent: entry.isUnsent,
                        onRetryUnsent: canRetryUnsent ? onRetry : nil,
                        canRewind: entry.historyAnchor != nil && entry.callerMessageId != nil,
                        onRollback: onRollback,
                        onStartSideChat: onStartSideChat,
                        onReplacePendingInject: onReplacePendingInject,
                        onRevokePendingInject: onRevokePendingInject,
                        onPreviewTurnRewind: onPreviewTurnRewind
                    )
                case .assistantText where entry.isUncheckedFinishNotice:
                    // Done, but no test checked it: one quiet line, not a bubble.
                    Text(entry.text)
                        .font(AgentTypography.font(10, minimum: 9))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, BurinSpacing.xl)
                        .accessibilityLabel(L10n.Chat.noticeAccessibility(entry.text))
                case .assistantText where entry.advisoryKind != nil:
                    // Typed runtime-feedback advisory (pace / decisive-write /
                    // required-tool nudge) — distinct icon/tint, not a plain
                    // "Warning:" bubble. Every other system note still renders
                    // through the standard .assistantText case below.
                    if let advisory = entry.advisoryKind {
                        Group {
                            if advisory.isReliabilityPrimitive {
                                // Harn reliability primitive (loop/thrash, budget
                                // guard, watchdog) — issue #1513.
                                ReliabilityAdvisoryView(kind: advisory, text: entry.text)
                            } else {
                                RuntimeFeedbackAdvisoryView(kind: advisory, text: entry.text)
                            }
                        }
                        .contextMenu {
                            sideChatAction
                            Button(L10n.Chat.copy) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(entry.text, forType: .string)
                            }
                        }
                    }
                case .assistantText:
                    VStack(alignment: .leading, spacing: 6) {
                        AssistantTextView(text: entry.text, isStreaming: entry.isStreaming, isPlanPhase: entry.isPlanPhase, entryId: entry.id, projectRoot: projectRoot)
                            .contextMenu {
                                sideChatAction
                                if !entry.isStreaming {
                                    Button(L10n.Chat.retryFromHere) { onRetry?() }
                                    Button(L10n.Chat.captureHypothesis) {
                                        postHypothesisCapture(
                                            entry: entry,
                                            sourceLabel: "Assistant message"
                                        )
                                    }
                                }
                                Button(L10n.Chat.copy) {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(entry.text, forType: .string)
                                }
                            }
                        NoticeActions(entry: entry)
                    }
                case .plannerQuestion:
                    PlannerQuestionBubbleView(
                        entry: entry,
                        isPending: pendingPlannerQuestionID == entry.id,
                        onSubmit: { answer in onSubmitPlannerAnswer?(entry.id, answer) },
                        onSkip: { onSkipPlannerQuestion?(entry.id) }
                    )
                case .plannerPlan:
                    PlannerPlanCardView(
                        entry: entry,
                        projectRoot: projectRoot,
                        onApprove: { onApprovePlannerPlan?(entry.id) },
                        onAskChanges: { changes in onAskPlannerPlanChanges?(entry.id, changes) },
                        onDiscard: { onDiscardPlannerPlan?(entry.id) }
                    )
                    .disabled(!plannerActionsAllowed)
                case .toolCall:
                    ToolCallView(entry: entry)
                        .contextMenu {
                            sideChatAction
                        }
                case .thinkingStep:
                    ThinkingStepView(text: entry.text)
                        .contextMenu {
                            sideChatAction
                        }
                case .subAgentActivity:
                    SubAgentActivityView(entry: entry)
                        .contextMenu {
                            sideChatAction
                        }
                case .explorationResult:
                    ExplorationResultView(entry: entry)
                        .contextMenu {
                            sideChatAction
                        }
                case .pipelinePhase:
                    PipelinePhaseView(text: entry.text)
                        .contextMenu {
                            sideChatAction
                        }
                case .artifact:
                    if let artifact = entry.artifact {
                        ArtifactRendererView(artifact: artifact)
                            .contextMenu {
                                sideChatAction
                                Button(L10n.Chat.copy) {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(artifact.fallback, forType: .string)
                                }
                            }
                    }
                }
            }

            // Per-message cost badge — shown for assistant responses with token data
            if let usage = entry.tokenUsage, entry.kind == .assistantText {
                MessageCostBadge(usage: usage, showUSD: CostTracker.shared.showExactUSD)
                    .padding(.leading, BurinSpacing.xl)
                    .padding(.top, BurinSpacing.xxs)
            }

            // Branch navigation — shown for assistant responses with siblings
            if branchInfo.total > 1 && entry.kind == .assistantText {
                BranchNavigatorView(
                    current: branchInfo.current,
                    total: branchInfo.total,
                    onSwitch: { onSwitchBranch?($0) }
                )
                .padding(.leading, BurinSpacing.xl)
                .padding(.top, BurinSpacing.xxs)
            }
        }
        .countingEvaluations(.messageRow)
    }
}

// MARK: - Branch Navigator View

struct BranchNavigatorView: View {
    let current: Int
    let total: Int
    var onSwitch: (Int) -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: BurinSpacing.xs) {
                        Button(action: { onSwitch(current - 2) }, label: {
                Image(systemName: "chevron.left")
                    .font(.burin(BurinFontSize.micro, weight: .medium))
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .disabled(current <= 1)
            .help(L10n.Chat.previousVariant)
            .accessibilityLabel(L10n.Chat.previousVariant)

            Text("\(current)/\(total)")
                .font(AgentTypography.font(10, weight: .medium, minimum: 9))

                        Button(action: { onSwitch(current) }, label: {
                Image(systemName: "chevron.right")
                    .font(.burin(BurinFontSize.micro, weight: .medium))
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .disabled(current >= total)
            .help(L10n.Chat.nextVariant)
            .accessibilityLabel(L10n.Chat.nextVariant)
        }
        .foregroundColor(isHovering ? .secondary : .gray.opacity(0.5))
        .onHover { isHovering = $0 }
    }
}

// MARK: - Thinking Step View

struct ThinkingStepView: View {
    let text: String
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.xs) {
            HStack(spacing: BurinSpacing.xsm) {
                Image(systemName: "lightbulb.fill")
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.yellow.opacity(0.7))

                Text(L10n.Chat.thinking)
                    .font(AgentTypography.font(11, weight: .medium, minimum: 10))
                    .foregroundColor(.gray)

                Spacer()

                                Button(action: { isExpanded.toggle() }, label: {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.gray)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .accessibilityLabel(isExpanded ? L10n.Chat.collapseThinking : L10n.Chat.expandThinking)
            }

            if isExpanded {
                Text(text)
                    .font(AgentTypography.font(10, minimum: 10))
                    .foregroundColor(.gray.opacity(0.7))
                    .textSelection(.enabled)
                    .lineLimit(nil)
            }
        }
        .padding(BurinSpacing.sm)
        .background(Color.yellow.opacity(0.04))
        .continuousCornerRadius(BurinCornerRadius.md)
        .padding(.horizontal, BurinSpacing.xs)
    }
}

struct UserMessageView: View {
    let text: String
    let entryId: UUID
    var injectState: ChatEntryInjectState?
    var isUnsent = false
    var onRetryUnsent: (() -> Void)?
    /// Harn's history holds this message, so the conversation can fork before it.
    var canRewind = false
    var onRollback: ((UUID) -> Void)?
    var onStartSideChat: (() -> Void)?
    var onReplacePendingInject: ((UUID, String) -> Void)?
    var onRevokePendingInject: ((UUID) -> Void)?
    var onPreviewTurnRewind: ((UUID) -> Void)?

    @State private var replacementText = ""
    @State private var isShowingReplacementAlert = false

    /// Parse the message text into segments: plain text and collapsed file attachments.
    private var segments: [UserMessageSegment] {
        UserMessageSegment.parse(text)
    }

    /// Pending-inject lifecycle visual treatment. In-flight and
    /// cancelled turns are visually distinct from delivered ones;
    /// revoked also strikes through. Delivered and regular
    /// (non-injected) turns render unchanged.
    private var bubbleOpacity: Double {
        switch injectState {
        case .pending, .replacing, .revoking: return 0.6
        case .revoked: return 0.45
        default: return 1.0
        }
    }

    private var bubbleStrikethrough: Bool {
        injectState == .revoked
    }

    private var canMutatePendingInject: Bool {
        injectState == .pending && (onReplacePendingInject != nil || onRevokePendingInject != nil)
    }

    private var canPreviewTurnRewind: Bool {
        canRewind && onPreviewTurnRewind != nil
    }

    /// Accessibility label suffix that distinguishes pending / failed /
    /// revoked from a normal delivered user turn without relying on color.
    private var accessibilityStateSuffix: String {
        switch injectState {
        case .pending:
            return ", pending delivery to agent"
        case .replacing:
            return ", replacing pending message"
        case .revoking:
            return ", revoking pending message"
        case .failed:
            return ", inject failed — running agent did not accept this steering"
        case .revoked:
            return ", revoked before delivery"
        case .delivered, .none:
            return isUnsent ? ", \(L10n.Chat.notSent)" : ""
        }
    }

    @ViewBuilder
    private var inlineStateBadge: some View {
        switch injectState {
        case .pending:
            Text("Pending")
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(BurinColors.textMuted)
        case .replacing:
            Text("Replacing")
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.orange)
        case .revoking:
            Text("Revoking")
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.orange)
        case .failed:
            Text("Failed")
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.red)
        case .revoked:
            Text("Revoked")
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(BurinColors.textMuted)
        case .delivered, .none:
            EmptyView()
        }
    }

    private var unsentLine: some View {
        HStack(spacing: BurinSpacing.sm) {
            Text(L10n.Chat.notSent)
                .foregroundColor(.red)
            if let onRetryUnsent {
                Button(L10n.Chat.sendAgain, action: onRetryUnsent)
                    .buttonStyle(.plain)
                    .plainButtonHover()
            }
        }
        .font(.burin(BurinFontSize.caption))
    }

    var body: some View {
        HStack(alignment: .top, spacing: BurinSpacing.sm) {
            Spacer(minLength: 30)
            VStack(alignment: .trailing, spacing: BurinSpacing.xs) {
                ForEach(segments) { segment in
                    switch segment.kind {
                    case .text:
                        Text(segment.displayText)
                            .font(.burin(BurinFontSize.bodyLarge))
                            .strikethrough(bubbleStrikethrough)
                            .textSelection(.enabled)
                            .padding(BurinSpacing.sm)
                            .background(BurinColors.diffChanged)
                            .continuousCornerRadius(BurinCornerRadius.lg)
                            .opacity(bubbleOpacity)
                    case .fileAttachment(let fileName):
                        CollapsedFileAttachmentView(fileName: fileName, fullContent: segment.displayText)
                            .opacity(bubbleOpacity)
                    }
                }
                inlineStateBadge
                    .accessibilityHidden(true)
                if isUnsent { unsentLine }
                if canPreviewTurnRewind {
                    Button(action: { onPreviewTurnRewind?(entryId) }, label: {
                        Image(systemName: "arrow.uturn.backward.circle")
                            .font(.burin(BurinFontSize.caption, weight: .medium))
                            .foregroundColor(BurinColors.textMuted)
                            .frame(width: 18, height: 18)
                    })
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .help(L10n.Rewind.messageHelp)
                    .accessibilityLabel("Rewind to before this turn")
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("User message: \(text)\(accessibilityStateSuffix)")
            .contextMenu {
                if let onStartSideChat {
                    Button("Open agent pane from here", action: onStartSideChat)
                }
                if canMutatePendingInject {
                    if onReplacePendingInject != nil {
                        Button("Replace Pending Message...") {
                            replacementText = text
                            isShowingReplacementAlert = true
                        }
                    }
                    if let onRevokePendingInject {
                        Button("Revoke Pending Message", role: .destructive) {
                            onRevokePendingInject(entryId)
                        }
                    }
                }
                Button(L10n.Chat.rollbackToHere) {
                    onRollback?(entryId)
                }
                if canPreviewTurnRewind {
                    Button("Rewind to Before This Turn...") {
                        onPreviewTurnRewind?(entryId)
                    }
                }
                Button(L10n.Chat.captureHypothesis) {
                    NotificationCenter.default.post(
                        name: .captureHumanHypothesis,
                        object: nil,
                        userInfo: [
                            "rawNote": text,
                            "sourceKind": "transcript",
                            "sourceLabel": "User message",
                            "conversationEntryID": entryId.uuidString
                        ]
                    )
                }
                Button(L10n.Chat.copy) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
            }
            .alert("Replace Pending Message", isPresented: $isShowingReplacementAlert) {
                TextField("Message", text: $replacementText)
                Button("Replace") {
                    onReplacePendingInject?(entryId, replacementText)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Update this injected message before the agent delivers it.")
            }
        }
        .padding(.horizontal, BurinSpacing.xs)
    }
}

private func postHypothesisCapture(entry: ChatEntry, sourceLabel: String) {
    NotificationCenter.default.post(
        name: .captureHumanHypothesis,
        object: nil,
        userInfo: [
            "rawNote": entry.text,
            "sourceKind": "transcript",
            "sourceLabel": sourceLabel,
            "conversationEntryID": entry.id.uuidString
        ]
    )
}
