//
//  AgentModeView+StreamingUI.swift
//  burin
//
// Streaming state UI: progress indicators, tool call rendering, pipeline trace views
//

import SwiftUI
import BurinCore

// MARK: - Agent Message Bubble

struct AgentMessageBubble: View {
    let entry: ChatEntry

    var body: some View {
        switch entry.kind {
        case .userMessage:
            HStack {
                Spacer()
                Text(entry.displayText ?? entry.text)
                    .font(AgentTypography.font(14, minimum: 13))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(BurinColors.accent.opacity(0.85))
                    .continuousCornerRadius(BurinCornerRadius.xl)
                    .frame(maxWidth: 600, alignment: .trailing)
            }
            .padding(.horizontal, 20)

        case .assistantText, .plannerQuestion, .plannerPlan:
            if !entry.text.isEmpty && entry.text != "(Cancelled)" {
                if entry.kind == .assistantText && entry.origin == .system {
                    systemNoticeRow
                } else {
                    HStack(alignment: .top, spacing: 8) {
                        // AI indicator
                        Circle()
                            .fill(BurinColors.accent.opacity(0.15))
                            .frame(width: 24, height: 24)
                            .overlay(
                                Image(systemName: "sparkles")
                                    .font(AgentTypography.font(11, minimum: 10))
                                    .foregroundColor(BurinColors.accent)
                            )

                        ChatMarkdownView(text: entry.text, isStreaming: entry.isStreaming)
                            .frame(maxWidth: 700, alignment: .leading)

                        Spacer()
                    }
                    .padding(.horizontal, 20)
                }
            }

        case .toolCall:
            SyntheticToolCallView(entry: entry)
                .padding(.horizontal, 20)
                .transition(.opacity.animation(.easeIn(duration: 0.15)))

        case .thinkingStep:
            // Only show thinking steps that have meaningful content (>10 chars)
            // to avoid flashing a brief empty/partial thinking bubble
            if entry.text.count > 10 || !entry.isStreaming {
                HStack(spacing: 6) {
                    Image(systemName: "brain")
                        .font(AgentTypography.font(10, minimum: 9))
                        .foregroundColor(BurinColors.reasoning.opacity(0.4))
                    Text(entry.text.prefix(200))
                        .font(AgentTypography.font(11, minimum: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 20)
            }

        case .subAgentActivity:
            SubAgentActivityView(entry: entry)
                .padding(.horizontal, 20)

        case .explorationResult:
            ExplorationResultView(entry: entry)
                .padding(.horizontal, 20)

        case .pipelinePhase:
            PipelinePhaseView(text: entry.text)
                .padding(.horizontal, 20)

        case .artifact:
            if let artifact = entry.artifact {
                ArtifactRendererView(artifact: artifact)
                    .frame(maxWidth: 700, alignment: .leading)
                    .padding(.horizontal, 20)
            }
        }
    }

    /// Burin talking about the run — a failure, a cancellation, a notice — as
    /// opposed to the model answering.
    ///
    /// These entries carry `origin == .system` but used to render through the
    /// assistant branch, sparkle avatar and all, so "Error: …" arrived looking
    /// exactly like a reply. The leading glyph also sits on the first text
    /// baseline rather than the top of the block, which is what put the avatar
    /// and a one-line message out of alignment.
    private var systemNoticeRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "info.circle")
                .font(AgentTypography.font(12, minimum: 11))
                .foregroundColor(.secondary)

            VStack(alignment: .leading, spacing: 6) {
                Text(NoticeLinkText.attributed(entry.text))
                    .font(AgentTypography.font(13, minimum: 12))
                    .foregroundColor(.secondary)
                    .tint(BurinColors.accent)
                    .textSelection(.enabled)
                    .accessibilityLabel(
                        L10n.Chat.noticeAccessibility(String(NoticeLinkText.attributed(entry.text).characters))
                    )
                NoticeKeySettingsButton(entry: entry)
            }
            .frame(maxWidth: 700, alignment: .leading)

            Spacer()
        }
        .padding(.horizontal, 20)
        .accessibilityElement(children: .contain)
    }
}

/// The way to the key settings under a failed turn whose fix is there.
struct NoticeKeySettingsButton: View {
    let entry: ChatEntry

    var body: some View {
        if entry.notice?.opensKeySettings == true {
            BurinActionButton(title: L10n.Settings.modelsAndKeys, isCompact: true) {
                NotificationCenter.default.post(name: .openSettings, object: SettingsDestination.apiKeys)
            }
            .accessibilityHint("Open model and API key settings")
        }
    }
}

// MARK: - Agent Tool Call View (Level 2 per-call row for real Harn tool calls)

/// Per-call row rendered inside `AgentToolCallGroupView`. Uses `ToolCallEntry`
/// from `TranscriptStore` so it has lifecycle, executor, duration, and error metadata.
struct AgentToolCallView: View {
    let entry: ToolCallEntry
    let projectRoot: String
    let onApplyCodemodPreview: ((ToolCallEntry, RuleCodemodResult) -> Void)?
    let onRestoreToolCall: ((ToolCallEntry, RestoreMode) -> Void)?
    let onCancelCommand: ((String, String) -> Void)?
    let forceExpanded: Bool
    /// Persistent per-conversation expand/peek state. Owned by the conversation
    /// so an expanded row or pinned diff peek survives re-render and new events
    /// (TUI #2699 parity). When not supplied (previews, isolated tests), a fresh
    /// store is created so the view is still self-contained.
    @ObservedObject private var expansion: ToolCallExpansionStore
    /// Restore is one hover away; a resting row carries no undo icon.
    @State private var isHovering = false

    init(
        entry: ToolCallEntry,
        projectRoot: String = "",
        expansion: ToolCallExpansionStore? = nil,
        forceExpanded: Bool = false,
        onApplyCodemodPreview: ((ToolCallEntry, RuleCodemodResult) -> Void)? = nil,
        onRestoreToolCall: ((ToolCallEntry, RestoreMode) -> Void)? = nil,
        onCancelCommand: ((String, String) -> Void)? = nil
    ) {
        self.entry = entry
        self.projectRoot = projectRoot
        self.onApplyCodemodPreview = onApplyCodemodPreview
        self.onRestoreToolCall = onRestoreToolCall
        self.onCancelCommand = onCancelCommand
        self.forceExpanded = forceExpanded
        let store = expansion ?? ToolCallExpansionStore()
        self.expansion = store
        // Auto-expand write and delete operations and terminal failures.
        // Also auto-expand background commands (issue #445) so the running
        // status, handle, and Cancel button are visible without an extra
        // click. The seed only applies the first time an id is seen, so a
        // user collapse is never re-expanded on the next render.
        let style = ToolPresentationRegistry.presentation(for: entry.name, kind: entry.kind)
        let autoExpand = style.verbosity == .expanded && entry.lifecycle.isTerminal
        let isBackgroundRunning = entry.command?.isBackgroundRunning ?? false
        let hasCodemodPreview = CodemodBatchPreview.parse(toolName: entry.name, rawOutput: entry.rawOutput) != nil
        let hasRuleToolResult = RuleToolResult.parse(toolName: entry.name, output: entry.rawOutput) != nil
        let shouldAutoExpand = autoExpand
            || entry.lifecycle == .failed
            || isBackgroundRunning
            || hasCodemodPreview
            || hasRuleToolResult
        store.seedExpandedIfUnseen(entry.id, expanded: shouldAutoExpand)
    }

    private var isExpanded: Bool { forceExpanded || expansion.isExpanded(entry.id) }
    private var isPeeked: Bool { expansion.isPeeked(entry.id) }

    /// Inline diff peek extracted from this edit call's args, when available.
    private var diffPeek: ToolCallDiffPeek? {
        ToolCallDiffPeek.from(entry: entry)
    }

    private var style: ToolVisualStyle {
        ToolPresentationRegistry.presentation(for: entry.name, kind: entry.kind)
    }

    private var verdict: RunVerdict? { RunVerdict.forToolCall(entry) }

    private var lifecyclePresentation: EventPresenter.AgentLifecyclePresentation? {
        EventPresenter.agentLifecyclePresentation(for: entry)
    }

    private var codemodPreview: CodemodBatchPreview? {
        CodemodBatchPreview.parse(toolName: entry.name, rawOutput: entry.rawOutput)
    }

    private var codemodPreviewToken: String? {
        codemodPreview?.id
    }

    private var toolColor: Color {
        if let lifecyclePresentation {
            return agentLifecycleColor(lifecyclePresentation.accent, error: entry.lifecycle == .failed)
        }
        return semanticColor(style.semanticColor, error: entry.lifecycle == .failed)
    }

    private var rowBackground: Color {
        if let lifecyclePresentation {
            return agentLifecycleColor(lifecyclePresentation.accent, error: entry.lifecycle == .failed).opacity(0.06)
        }
        return style.semanticColor == .edit || style.semanticColor == .destructive
            ? Color.orange.opacity(0.04)
            : Color.clear
    }

    private var accessibilityLabel: String {
        let action = isExpanded ? "Collapse details" : "Expand details"
        if let lifecyclePresentation {
            return String(localized: "\(lifecyclePresentation.accessibilityLabel). \(action)")
        }
        return isExpanded ? L10n.ArtifactPreview.collapseToolCall : L10n.ArtifactPreview.expandToolCall
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                if forceExpanded {
                    rowButtonContent
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Tool details shown")
                        .accessibilityValue(entry.lifecycle == .stopped ? L10n.AgentSessions.stopped : "")
                } else {
                    Button(action: { expansion.toggleExpanded(entry.id) }, label: {
                        rowButtonContent
                    })
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel(accessibilityLabel)
                    .accessibilityValue(entry.lifecycle == .stopped ? L10n.AgentSessions.stopped : "")
                }

                peekButton

                restoreMenu
                    .opacity(isHovering ? 1 : 0)
            }

            if isPeeked, let diffPeek {
                ToolCallDiffPeekView(peek: diffPeek, inlineLineBudget: expansion.inlinePeekLineBudget)
                    .padding(.leading, 16)
            }

            if isExpanded {
                if let lifecyclePresentation {
                    expandedLifecycleDetails(lifecyclePresentation)
                } else {
                    expandedRawIO
                }
            }
        }
        .padding(.vertical, 1)
        .background(rowBackground)
        .continuousCornerRadius(BurinCornerRadius.sm)
        .onHover { isHovering = $0 }
        .onChange(of: codemodPreviewToken) { _, token in
            if token != nil {
                expansion.setExpanded(entry.id, true)
            }
        }
    }

    /// Inline diff-peek toggle for edit calls (TUI `/peek` parity). Only shown
    /// when the call carries an extractable file edit; pins/unpins the inline
    /// diff under the row via the persistent expansion store.
    @ViewBuilder
    private var peekButton: some View {
        if diffPeek != nil {
            Button(action: { expansion.togglePeeked(entry.id) }, label: {
                Image(systemName: isPeeked ? "eye.slash" : "eye")
                    .font(AgentTypography.font(11, minimum: 10))
                    .foregroundColor(isPeeked ? BurinColors.accent : .secondary)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .fixedSize()
            .help(isPeeked ? "Hide the inline diff preview" : "Peek the inline diff preview")
            .accessibilityLabel(isPeeked ? "Hide diff preview" : "Peek diff preview")
        }
    }

    private var rowButtonContent: some View {
        HStack(spacing: 6) {
            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                .font(AgentTypography.font(9, minimum: 8))
                .foregroundColor(.gray)
                .frame(width: 10)

            Image(systemName: lifecyclePresentation?.symbolName ?? style.symbolName)
                .font(AgentTypography.font(11, minimum: 10))
                .foregroundColor(toolColor)

            Text(lifecyclePresentation?.headline ?? ToolPresentationRegistry.displayTitle(
                for: entry.name, title: entry.title, fallback: style.label
            ))
                .font(AgentTypography.font(11, weight: .medium, minimum: 10))
                .foregroundColor(toolColor)

            inputSummary

            Spacer()

            if let executor = entry.executor {
                Text(executorBadgeLabel(executor))
                    .font(AgentTypography.font(9, minimum: 8))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.08))
                    .continuousCornerRadius(3)
            }

            if let ms = entry.totalDurationMs {
                Text(formatToolCallDurationMs(ms))
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.secondary)
            }

            if let error = entry.error {
                Text(error.category.displayLabel)
                    .font(AgentTypography.font(9, minimum: 8))
                    .foregroundColor(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(errorCategoryColor(error.category))
                    .continuousCornerRadius(3)
            }

            lifecycleStatusIcon
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var inputSummary: some View {
        if let lifecyclePresentation {
            if let detail = lifecyclePresentation.detail {
                Text(detail)
                    .font(AgentTypography.font(11, minimum: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            if let inputPreview = lifecyclePresentation.inputPreview {
                Text(inputPreview)
                    .font(AgentTypography.font(10, minimum: 9).monospaced())
                    .foregroundColor(.secondary.opacity(0.8))
                    .lineLimit(1)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.06))
                    .continuousCornerRadius(3)
            }
        } else if let verdict {
            if let command = verdict.command {
                Text("Ran \(command)").font(AgentTypography.font(11, minimum: 10)).foregroundColor(.secondary).lineLimit(1)
            }
        } else if let rawInput = entry.rawInput {
            let summary = ToolSummarizer.summarizeInput(
                name: entry.name, input: rawInput, kind: entry.kind)
            if !summary.isEmpty {
                Text(summary)
                    .font(AgentTypography.font(11, minimum: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        } else if let partial = entry.rawInputPartial,
                  !partial.isEmpty,
                  !entry.lifecycle.isTerminal {
            Text(String(partial.prefix(60)))
                .font(AgentTypography.font(10, minimum: 9).monospaced())
                .foregroundColor(.secondary.opacity(0.7))
                .lineLimit(1)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Color.secondary.opacity(0.06))
                .continuousCornerRadius(3)
        }
    }

    @ViewBuilder
    private var restoreMenu: some View {
        if entry.lifecycle.isTerminal, onRestoreToolCall != nil {
            Menu {
                restoreButton(.files)
                restoreButton(.convo)
                restoreButton(.both)
            } label: {
                Image(systemName: "arrow.uturn.backward.circle")
                    .chromeIcon(font: AgentTypography.font(11, minimum: 10))
            }
            .chromeIconMenu()
            .help("Restore tool call")
            .accessibilityLabel("Restore tool call")
        }
    }

    private func restoreButton(_ mode: RestoreMode) -> some View {
        // menu-item-ok: only placed inside the restore Menu.
        Button {
            onRestoreToolCall?(entry, mode)
        } label: {
            Label(mode.displayName, systemImage: restoreModeSymbol(mode))
        }
        .help(mode.explanation)
    }

    private func restoreModeSymbol(_ mode: RestoreMode) -> String {
        switch mode {
        case .files: return "doc.badge.arrow.up"
        case .convo: return "text.bubble"
        case .both: return "arrow.triangle.2.circlepath"
        }
    }

    @ViewBuilder
    private var lifecycleStatusIcon: some View {
        // Background commands report `running` even after the Harn
        // tool-call has technically completed (the agent saw the
        // running envelope). Show the spinner until the command's own
        // status moves on.
        if entry.command?.isBackgroundRunning == true && entry.lifecycle != .stopped {
            ProgressView()
                .scaleEffect(0.5)
                .frame(width: 14, height: 14)
                .help("Running in background")
        } else {
            switch entry.lifecycle {
            case .parsing, .pendingExecution, .executing:
                ProgressView()
                    .scaleEffect(0.5)
                    .frame(width: 14, height: 14)
            case .completed:
                completedIcon
            case .failed:
                Image(systemName: "xmark.circle.fill")
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.red)
            case .stopped:
                Text(L10n.AgentSessions.stopped)
                    .font(AgentTypography.font(BurinFontSize.label, minimum: BurinFontSize.caption))
                    .foregroundColor(.secondary)
            case .parseAborted:
                EmptyView()
            }
        }
    }

    /// Pick the post-success icon based on the command's terminal
    /// status when present — a `killed` / `timed_out` envelope still
    /// has `lifecycle == .completed` (the agent loop dispatched fine)
    /// but the user sees a non-green chip so the supervisory state is
    /// obvious at a glance.
    @ViewBuilder
    private var completedIcon: some View {
        if let verdict {
            VerdictStatusIcon(kind: verdict.kind)
        } else if let status = entry.command?.status {
            switch status {
            case "killed":
                Image(systemName: "xmark.octagon.fill")
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.gray)
            case "timed_out":
                Image(systemName: "clock.badge.exclamationmark")
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.yellow)
            case "blocked":
                Image(systemName: "hand.raised.slash")
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.orange)
            case "spawn_failed":
                Image(systemName: "xmark.circle.fill")
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.red)
            default:
                let exitOK = (entry.command?.exitCode ?? 0) == 0
                Image(systemName: exitOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(exitOK ? .green : .orange)
            }
        } else {
            Image(systemName: "checkmark.circle.fill")
                .font(AgentTypography.font(10, minimum: 9))
                .foregroundColor(.green)
        }
    }

    @ViewBuilder
    private var expandedRawIO: some View {
        VStack(alignment: .leading, spacing: 4) {
            // Error message
            if let error = entry.error {
                Text(error.message)
                    .font(AgentTypography.font(11, minimum: 10))
                    .foregroundColor(.red.opacity(0.85))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color.red.opacity(0.04))
                    .continuousCornerRadius(BurinCornerRadius.sm)
            }
            // Command-runner v2 lifecycle card (issue #445). Replaces
            // the raw JSON dump for `run` results with structured
            // status / pid / handle / artifact rendering.
            // A verify result carries model-facing guidance and raw fields, so only its verdict shows.
            if let verdict {
                VerdictDetailsView(verdict: verdict)
            } else if entry.command != nil {
                AgentCommandLifecycleCard(entry: entry, onCancelCommand: onCancelCommand)
            } else if ToolPresentation.canonicalName(entry.name) == "verify" {
                EmptyView()
            } else if let ruleResult = RuleToolResult.parse(toolName: entry.name, output: entry.rawOutput) {
                AgentRuleToolResultView(
                    entry: entry,
                    result: ruleResult,
                    onApplyCodemodPreview: onApplyCodemodPreview
                )
            } else if let preview = codemodPreview {
                CodemodBatchReviewView(preview: preview, projectRoot: projectRoot)
            } else if let rawOutput = entry.rawOutput {
                let text = rawOutput.stringValue ?? rawOutput.displayString
                if !text.isEmpty {
                    ScrollView {
                        Text(text)
                            .font(AgentTypography.font(11, minimum: 10))
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 200)
                    .padding(8)
                    .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
                    .continuousCornerRadius(BurinCornerRadius.sm)
                }
            }
        }
    }

    @ViewBuilder
    private func expandedLifecycleDetails(
        _ presentation: EventPresenter.AgentLifecyclePresentation
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let inputFullText = presentation.inputFullText {
                Text("Resume input")
                    .font(AgentTypography.font(10, weight: .medium, minimum: 9))
                    .foregroundColor(toolColor)
                ScrollView {
                    Text(inputFullText)
                        .font(AgentTypography.font(11, minimum: 10))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 140)
                .padding(8)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
                .continuousCornerRadius(BurinCornerRadius.sm)
            }
            expandedRawIO
        }
    }
}

// MARK: - Synthetic Tool Call View (legacy ChatEntry-based, for IDE-generated entries)

/// Used only for synthetic tool call entries created by the IDE itself
/// (auto_format, auto_validation, change_summary). Real Harn tool calls
/// render via `AgentToolCallView` (ToolCallEntry) inside `AgentToolCallGroupView`.
struct SyntheticToolCallView: View {
    let entry: ChatEntry
    @State private var isExpanded: Bool

    init(entry: ChatEntry) {
        self.entry = entry
        let style = ToolPresentationRegistry.presentation(for: entry.toolName ?? "")
        self._isExpanded = State(initialValue: style.verbosity == .expanded || entry.isToolError)
    }

    private var style: ToolVisualStyle {
        ToolPresentationRegistry.presentation(for: entry.toolName ?? "")
    }

    private var toolColor: Color {
        semanticColor(style.semanticColor, error: entry.isToolError)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(action: { isExpanded.toggle() }, label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(AgentTypography.font(9, minimum: 8))
                        .foregroundColor(.gray)
                        .frame(width: 10)
                    Image(systemName: style.symbolName)
                        .font(AgentTypography.font(11, minimum: 10))
                        .foregroundColor(toolColor)
                    Text(style.label)
                        .font(AgentTypography.font(11, weight: .medium, minimum: 10))
                        .foregroundColor(toolColor)
                    if let input = entry.toolInput {
                        Text(input)
                            .font(AgentTypography.font(11, minimum: 10))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if entry.toolResult != nil {
                        Image(systemName: entry.isToolError ? "xmark.circle.fill" : "checkmark.circle.fill")
                            .font(AgentTypography.font(10, minimum: 9))
                            .foregroundColor(entry.isToolError ? .red : .green)
                    }
                }
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .accessibilityLabel(isExpanded ? L10n.ArtifactPreview.collapseToolCall : L10n.ArtifactPreview.expandToolCall)

            if isExpanded, let result = entry.toolResult {
                ScrollView {
                    Text(result)
                        .font(AgentTypography.font(11, minimum: 10))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 200)
                .padding(8)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
                .continuousCornerRadius(BurinCornerRadius.sm)
            }
        }
        .padding(.vertical, 2)
        .background(style.semanticColor == .edit || style.semanticColor == .destructive
            ? Color.orange.opacity(0.04) : Color.clear)
        .continuousCornerRadius(BurinCornerRadius.sm)
    }
}

// MARK: - Shared presentation helpers

func semanticColor(_ semantic: SemanticColor, error: Bool) -> Color {
    if error { return .red }
    switch semantic {
    case .read: return BurinColors.info
    case .edit: return .orange
    case .destructive: return .red.opacity(0.8)
    case .execute: return .green
    case .neutral: return .secondary
    }
}

func agentLifecycleColor(_ accent: EventPresenter.AgentLifecycleAccent, error: Bool) -> Color {
    if error { return .red }
    switch accent {
    case .pause: return .yellow.opacity(0.9)
    case .resume: return .green
    case .await: return BurinColors.reasoning.opacity(0.85)
    }
}

func executorBadgeLabel(_ executor: ACPToolExecutor) -> String {
    switch executor {
    case .harnBuiltin: return "harn"
    case .hostBridge: return "host bridge"
    case .providerNative: return "provider"
    case .mcpServer(let name): return "mcp:\(name)"
    case .unknown(let raw): return raw
    }
}

/// Colour a failed call by who has to act on it.
///
/// Red is an accusation — it reads as "the model got this wrong" — so it is
/// reserved for failures in the agent's own work. Deliberately exhaustive over
/// Harn's vocabulary rather than falling through a `default:`: a category Harn
/// adds arrives with the regenerated bindings and breaks this switch, which is
/// the prompt to decide whose fault the new category is instead of defaulting it
/// to the model's.
func errorCategoryColor(_ category: ToolCallError.Category) -> Color {
    switch category {
    // The user or a policy said no. Not a fault at all.
    case .permissionDenied, .rejectedLoop: return .orange
    // Transient, and retrying is the whole remedy.
    case .timeout, .network, .resourceBusy: return .yellow.opacity(0.85)
    // The call never reported an outcome of its own.
    case .cancelled, .abandonedAtLoopExit: return .gray
    // The agent's own work: bad arguments, a failing tool, unreadable output.
    case .schemaValidation, .toolError, .parseAborted: return .red
    // The machinery around the agent. Rendering these red blames the model for
    // a broken bridge or an unprovisioned host.
    case .mcpServerError, .hostBridgeError, .environment: return .yellow.opacity(0.85)
    case .unknown: return .red
    }
}

func formatToolCallDurationMs(_ ms: UInt64) -> String {
    if ms < 1_000 { return "\(ms)ms" }
    let seconds = Double(ms) / 1_000
    return seconds < 10 ? String(format: "%.1fs", seconds) : "\(Int(seconds))s"
}

// MARK: - Artifact Card View

struct ArtifactCardView: View {
    let artifact: FileArtifact
    var onClose: () -> Void
    var onEdit: (String) -> Void
    @State private var isEditing = false
    @State private var editableContent: String = ""

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 6) {
                Image(systemName: FileIcons.icon(for: artifact.fileName))
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(FileIcons.color(for: artifact.fileName))

                Text(artifact.fileName)
                    .font(AgentTypography.font(12, weight: .medium, minimum: 11))
                    .foregroundColor(.primary)
                    .lineLimit(1)

                Text(shortenPath(artifact.filePath))
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.gray.opacity(0.5))
                    .lineLimit(1)

                Spacer()

                if artifact.isEditable {
                    Button(action: {
                        if isEditing {
                            onEdit(editableContent)
                            isEditing = false
                        } else {
                            editableContent = artifact.content
                            isEditing = true
                        }
                    }, label: {
                        Image(systemName: isEditing ? "checkmark" : "pencil")
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(isEditing ? .green : .gray)
                    })
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .help(isEditing ? L10n.ArtifactPreview.saveChanges : L10n.ArtifactPreview.editFile)
                    .accessibilityLabel(isEditing ? L10n.ArtifactPreview.saveChanges : L10n.ArtifactPreview.editFile)
                }

                Button(action: {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(artifact.filePath, forType: .string)
                }, label: {
                    Image(systemName: "doc.on.doc")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.gray)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(L10n.ArtifactPreview.copyFilePath)
                .accessibilityLabel(L10n.ArtifactPreview.copyFilePath)

                // Open in IDE mode
                Button(action: {
                    NotificationCenter.default.post(
                        name: .openFileInEditor,
                        object: nil,
                        userInfo: ["filePath": artifact.filePath]
                    )
                }, label: {
                    Image(systemName: "arrow.up.right.square")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.gray)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(L10n.ArtifactPreview.openInEditor)
                .accessibilityLabel(L10n.ArtifactPreview.openInEditor)

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.gray)
                }
                .buttonStyle(.plain)
                .plainButtonHover()
                .accessibilityLabel(L10n.ArtifactPreview.close)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            // Content with syntax highlighting
            ScrollView([.horizontal, .vertical]) {
                if isEditing {
                    TextEditor(text: $editableContent)
                        .font(AgentTypography.font(12, minimum: 11))
                        .scrollContentBackground(.hidden)
                } else {
                    SyntaxHighlightedText(
                        content: artifact.content,
                        language: artifact.language
                    )
                    .padding(8)
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
        .background(Color(nsColor: .textBackgroundColor))
        .continuousCornerRadius(BurinCornerRadius.lg)
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.lg, style: .continuous)
                .stroke(BurinColors.accent.opacity(0.15), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.05), radius: 4, y: 2)
    }

    private func numberedContent(_ content: String) -> AttributedString {
        let lines = content.components(separatedBy: "\n")
        let lineNumWidth = String(lines.count).count
        var result = ""
        for (i, line) in lines.enumerated() {
            let num = String(i + 1).padding(toLength: lineNumWidth, withPad: " ", startingAt: 0)
            result += "\(num)  \(line)\n"
        }
        return AttributedString(result)
    }

    private func shortenPath(_ path: String) -> String {
        let components = path.components(separatedBy: "/")
        if components.count > 3 {
            return components.suffix(3).joined(separator: "/")
        }
        return path
    }
}

// MARK: - Artifact Manager

@MainActor
class ArtifactManager: ObservableObject {
    static let shared = ArtifactManager()

    @Published var artifacts: [FileArtifact] = []

    /// Map from ChatEntry ID to artifact IDs shown after that entry
    private var entryArtifactMap: [UUID: [UUID]] = [:]

    func addArtifact(_ artifact: FileArtifact, afterEntry entryId: UUID? = nil) {
        artifacts.append(artifact)
        if let entryId = entryId {
            entryArtifactMap[entryId, default: []].append(artifact.id)
        }
    }

    func addArtifacts(_ newArtifacts: [FileArtifact], afterEntry entryId: UUID? = nil) {
        artifacts.append(contentsOf: newArtifacts)
        if let entryId = entryId {
            entryArtifactMap[entryId, default: []].append(contentsOf: newArtifacts.map(\.id))
        }
    }

    func removeArtifact(id: UUID) {
        artifacts.removeAll { $0.id == id }
        for key in entryArtifactMap.keys {
            entryArtifactMap[key]?.removeAll { $0 == id }
        }
    }

    func updateContent(id: UUID, content: String) {
        if let idx = artifacts.firstIndex(where: { $0.id == id }) {
            artifacts[idx].content = content
        }
    }

    func clearAll() {
        artifacts.removeAll()
        entryArtifactMap.removeAll()
    }

    func artifactsForToolCall(entryId: UUID) -> [FileArtifact] {
        guard let ids = entryArtifactMap[entryId] else { return [] }
        return ids.compactMap { id in artifacts.first(where: { $0.id == id }) }
    }

    private init() {}
}

// MARK: - Syntax Highlighted Text View

/// Renders code content with syntax highlighting using the MultiLanguageHighlighter.
/// Includes line numbers in a gutter.
struct SyntaxHighlightedText: View {
    let content: String
    let language: String
    @ObservedObject private var themeManager = ThemeManager.shared

    var body: some View {
        let highlighter = MultiLanguageHighlighter()
        let attributed = highlighter.getAttributedString(
            for: content,
            language: language,
            colors: themeManager.colors,
            fontSize: 11.0
        )
        let lines = content.components(separatedBy: "\n")
        let lineNumWidth = String(lines.count).count

        HStack(alignment: .top, spacing: 0) {
            // Line number gutter
            VStack(alignment: .trailing, spacing: 0) {
                ForEach(1...max(1, lines.count), id: \.self) { num in
                    Text("\(num)")
                        .font(AgentTypography.font(10, minimum: 9))
                        .foregroundColor(.gray.opacity(0.35))
                        .frame(width: CGFloat(lineNumWidth * 8 + 12), alignment: .trailing)
                        .frame(height: 15)
                }
            }
            .padding(.trailing, 6)

            // Syntax highlighted content
            Text(AttributedString(attributed))
                .font(AgentTypography.font(11, minimum: 10))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
    }
}

// MARK: - Notification Names

extension Notification.Name {
    static let toggleAgentMode = Notification.Name("burin.toggleAgentMode")
    static let openFileInEditor = Notification.Name("burin.openFileInEditor")
    static let revealDirectoryInTree = Notification.Name("burin.revealDirectoryInTree")
    /// Transcript → `.harn.prompt` template navigation (#95). Payload:
    /// `{ promptId: String, outputOffset: Int }`. The editor observer
    /// resolves the span via burin/promptProvenance, opens the
    /// template file, and emits a `.goToLine` with `flash: true` so
    /// the originating line flashes briefly — matches Xcode's
    /// jump-to-definition feel.
    static let openPromptTemplateSpan = Notification.Name("burin.openPromptTemplateSpan")
}

// MARK: - Helper

private func shortenPath(_ path: String) -> String {
    let components = path.components(separatedBy: "/")
    if components.count > 3 {
        return components.suffix(3).joined(separator: "/")
    }
    return path
}
