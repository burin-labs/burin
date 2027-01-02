//
//  AgentToolCallGroupView.swift
//  burin
//
//  Two-level progressive-expand view for a run of consecutive same-kind tool
//  calls in the agent sidebar.
//
//  Level 1 (default): rolled-up row — "🔍 3 searches · 1.8s"
//  Level 2 (click rollup): expanded list of per-call `AgentToolCallView` rows
//  Per-row chevron (existing): raw input + output / error via `AgentToolCallView`
//
//  The view is wired to `TranscriptStore` via `@ObservedObject`; SwiftUI
//  re-renders whenever any mutation is applied to the store, so live
//  partial-arg streaming and lifecycle transitions appear without polling.
//

import BurinCore
import SwiftUI

// MARK: - AgentToolCallGroupView

/// Renders a group of consecutive same-kind `ToolCallEntry` items as a
/// progressive-expand widget. Caller is responsible for grouping; this view
/// renders exactly the IDs it is given.
struct AgentToolCallGroupView: View {
    @ObservedObject var store: TranscriptStore
    /// ACP toolCallIds of the entries in this group, in emission order.
    let ids: [String]
    let projectRoot: String
    let forceSingleCallDetail: Bool
    let onApplyCodemodPreview: ((ToolCallEntry, RuleCodemodResult) -> Void)?
    let onRestoreToolCall: ((ToolCallEntry, RestoreMode) -> Void)?
    let onCancelCommand: ((String, String) -> Void)?
    /// Persistent per-conversation expand/peek state (TUI #2699 parity). The
    /// group's own expanded flag is keyed by a stable group id derived from the
    /// member ids so it survives re-render. When not supplied (previews,
    /// isolated tests) a fresh store is created and seeded with
    /// `isGroupExpanded`.
    @ObservedObject private var expansion: ToolCallExpansionStore

    /// Stable key for this group's expanded state. The first member id is the
    /// group's identity (matches `TranscriptView.ToolCallGroup.groupId`), so
    /// the prefix keeps it from colliding with a per-call row of the same id.
    private var groupKey: String { "group:\(ids.first ?? "")" }

    init(
        store: TranscriptStore,
        ids: [String],
        projectRoot: String = "",
        expansion: ToolCallExpansionStore? = nil,
        isGroupExpanded: Bool = false,
        forceSingleCallDetail: Bool = false,
        onApplyCodemodPreview: ((ToolCallEntry, RuleCodemodResult) -> Void)? = nil,
        onRestoreToolCall: ((ToolCallEntry, RestoreMode) -> Void)? = nil,
        onCancelCommand: ((String, String) -> Void)? = nil
    ) {
        self.store = store
        self.ids = ids
        self.projectRoot = projectRoot
        self.forceSingleCallDetail = forceSingleCallDetail
        self.onApplyCodemodPreview = onApplyCodemodPreview
        self.onRestoreToolCall = onRestoreToolCall
        self.onCancelCommand = onCancelCommand
        let resolved = expansion ?? ToolCallExpansionStore()
        self.expansion = resolved
        resolved.seedExpandedIfUnseen("group:\(ids.first ?? "")", expanded: isGroupExpanded)
    }

    private var isGroupExpanded: Bool { expansion.isExpanded(groupKey) }

    // MARK: - Derived state

    private var entries: [ToolCallEntry] {
        ids.compactMap { store.toolCall(for: $0) }
    }

    private var primaryKind: ACPToolKind {
        entries.first.flatMap { $0.kind }
            ?? entries.first.map { ToolPresentationRegistry.kind(forName: $0.name) }
            ?? .other
    }

    private var style: ToolVisualStyle {
        ToolPresentationRegistry.presentation(for: primaryKind)
    }

    private var totalDurationMs: UInt64? {
        let durations = entries.compactMap(\.totalDurationMs)
        guard !durations.isEmpty else { return nil }
        return durations.reduce(0, +)
    }

    private var hasAnyError: Bool { entries.contains { $0.lifecycle == .failed } }
    private var hasStopped: Bool { entries.contains { $0.lifecycle == .stopped } }
    private var isAnyActive: Bool { entries.contains { !$0.lifecycle.isTerminal } }

    // MARK: - Body

    var body: some View {
        if entries.count == 1, let entry = entries.first {
            AgentToolCallView(
                entry: entry,
                projectRoot: projectRoot,
                expansion: expansion,
                forceExpanded: forceSingleCallDetail,
                onApplyCodemodPreview: onApplyCodemodPreview,
                onRestoreToolCall: onRestoreToolCall,
                onCancelCommand: onCancelCommand
            )
        } else {
            VStack(alignment: .leading, spacing: 1) {
                // Level 1: rollup row
                Button(action: toggleGroupExpansion, label: {
                    rollupRowContent
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(rollupAccessibilityLabel)
                .accessibilityValue(rollupAccessibilityValue)
                .accessibilityHint(isGroupExpanded
                    ? "Collapse the individual tool-call rows"
                    : "Expand to review each tool call in this group")

                // Level 2: per-call rows
                if isGroupExpanded {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(entries) { entry in
                            AgentToolCallView(
                                entry: entry,
                                projectRoot: projectRoot,
                                expansion: expansion,
                                onApplyCodemodPreview: onApplyCodemodPreview,
                                onRestoreToolCall: onRestoreToolCall,
                                onCancelCommand: onCancelCommand
                            )
                                .padding(.leading, 16)
                        }
                    }
                    .transition(.opacity.animation(BurinMotion.standard))
                }
            }
            .padding(.vertical, 2)
            .background(style.semanticColor == .edit || style.semanticColor == .destructive
                ? Color.orange.opacity(0.04) : Color.clear)
            .continuousCornerRadius(BurinCornerRadius.sm)
        }
    }

    // MARK: - Helpers

    private func toggleGroupExpansion() {
        expansion.toggleExpanded(groupKey)
    }

    private var rollupRowContent: some View {
        HStack(spacing: 6) {
            Image(systemName: isGroupExpanded ? "chevron.down" : "chevron.right")
                .font(AgentTypography.font(9, minimum: 8))
                .foregroundColor(.gray)
                .frame(width: 10)

            Image(systemName: style.symbolName)
                .font(AgentTypography.font(11, minimum: 10))
                .foregroundColor(groupColor)

            Text(rollupLabel)
                .font(AgentTypography.font(11, weight: .medium, minimum: 10))
                .foregroundColor(groupColor)

            // The call in flight stays visible on the folded row.
            if let activeEntry = entries.last(where: { !$0.lifecycle.isTerminal }),
               let inFlight = inFlightText(activeEntry),
               !inFlight.isEmpty {
                Text(String(inFlight.prefix(40)))
                    .font(AgentTypography.font(10, minimum: 9).monospaced())
                    .foregroundColor(.secondary.opacity(0.7))
                    .lineLimit(1)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.06))
                    .continuousCornerRadius(3)
            }

            Spacer()

            if let ms = totalDurationMs {
                Text(formatToolCallDurationMs(ms))
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.secondary)
            }

            groupStatusIcon
        }
        .contentShape(Rectangle())
    }

    private func inFlightText(_ entry: ToolCallEntry) -> String? {
        if let partial = entry.rawInputPartial { return partial }
        guard let rawInput = entry.rawInput else { return nil }
        return ToolSummarizer.summarizeInput(name: entry.name, input: rawInput, kind: entry.kind)
    }

    private var rollupLabel: String {
        let count = entries.count
        guard count > 0 else { return style.label }
        if count == 1, let entry = entries.first {
            // Single call: show the input summary inline
            if let rawInput = entry.rawInput {
                let summary = ToolSummarizer.summarizeInput(
                    name: entry.name, input: rawInput, kind: entry.kind)
                if !summary.isEmpty {
                    return "\(style.label), \(summary)"
                }
            } else if entry.rawInputPartial == nil {
                // Pending / no args yet
                return style.label
            }
            return style.label
        }
        // A folded activity run that mixes reads, commands and plans says
        // what it did by kind rather than naming its first member's family.
        if let activity = TranscriptActivitySummary.label(for: entries) {
            return activity
        }
        // Multiple calls: defer to EventPresenter for family-aware
        // labels (web_search → "Searched the web 3×", MCP/LSP variants)
        // and fall back to the generic "3 searches" form when the group
        // doesn't map to a typed family.
        let family = EventPresenter.family(for: entries.first!)
        if family != .default, family != .subagent, family != .agentLifecycle {
            let groupRow = EventPresenter.makeGroupRow(family: family, calls: entries)
            let base = EventPresenter.groupLabel(for: groupRow)
            if !groupRow.samples.isEmpty {
                let samplesJoined = groupRow.samples.prefix(3).joined(separator: ", ")
                return "\(base), \(samplesJoined)"
            }
            return base
        }
        return "\(count) \(pluralizedStyleLabel)"
    }

    private var pluralizedStyleLabel: String {
        let label = style.label.lowercased()
        if label.hasSuffix("ch") || label.hasSuffix("sh") || label.hasSuffix("s") || label.hasSuffix("x") {
            return "\(label)es"
        }
        if label.hasSuffix("y") {
            return "\(label.dropLast())ies"
        }
        return "\(label)s"
    }

    private var rollupAccessibilityLabel: String {
        let prefix = entries.count == 1 ? "Tool call" : "Tool call group"
        return "\(prefix): \(rollupLabel)"
    }

    private var rollupAccessibilityValue: String {
        let expansion = isGroupExpanded ? "Expanded" : "Collapsed"
        let status: String
        if isAnyActive {
            status = "Running"
        } else if hasAnyError {
            status = "Failed"
        } else if hasStopped {
            status = L10n.AgentSessions.stopped
        } else {
            status = "Completed"
        }
        return "\(expansion), \(status)"
    }

    private var groupColor: Color {
        semanticColor(style.semanticColor, error: hasAnyError)
    }

    @ViewBuilder
    private var groupStatusIcon: some View {
        if isAnyActive {
            ProgressView()
                .scaleEffect(0.5)
                .frame(width: 14, height: 14)
        } else if hasAnyError {
            Image(systemName: "xmark.circle.fill")
                .font(AgentTypography.font(10, minimum: 9))
                .foregroundColor(.red)
        } else if hasStopped {
            Text(L10n.AgentSessions.stopped)
                .font(AgentTypography.font(BurinFontSize.label, minimum: BurinFontSize.caption))
                .foregroundColor(.secondary)
        } else {
            Image(systemName: "checkmark.circle.fill")
                .font(AgentTypography.font(10, minimum: 9))
                .foregroundColor(.green)
        }
    }
}
