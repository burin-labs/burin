//
//  DebugThreadTreeView.swift
//  BurinApp
//
//  Harn-aware thread forest rendering for the debugger sidebar. The
//  underlying rows are still plain DAP threads; optional Harn extensions
//  add parentage, lifecycle status, and suspension details.
//

import SwiftUI
import LSPClient

extension DebugSidebarView {
    var threadsSection: some View {
        DisclosureGroup(isExpanded: $threadsExpanded) {
            let roots = HarnDebugThreadPresenter.forest(from: debugManager.threads)
            if roots.isEmpty {
                Text("No threads")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .padding(.leading, 16)
                    .padding(.vertical, 4)
            } else {
                ForEach(roots) { node in
                    DebugThreadTreeRow(
                        node: node,
                        depth: 0,
                        selectedThreadId: debugManager.selectedThreadId,
                        eventDates: debugManager.threadEventDates,
                        onSelect: { thread in
                            Task { await debugManager.selectThread(thread) }
                        }
                    )
                }
            }
        } label: {
            sectionHeader("Threads", icon: "rectangle.3.group")
        }
        .padding(.horizontal, 8)
    }
}

private struct DebugThreadTreeRow: View {
    let node: DebugThreadTreeNode
    let depth: Int
    let selectedThreadId: Int?
    let eventDates: [Int: Date]
    let onSelect: (DAPThread) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                onSelect(node.thread)
            } label: {
                HStack(spacing: 5) {
                    Color.clear
                        .frame(width: CGFloat(depth * 12))
                        .fixedSize()

                    Image(systemName: isSelected ? "arrowtriangle.right.fill" : HarnDebugThreadPresenter.iconName(for: node.thread))
                        .font(.system(size: isSelected ? 7 : 10, weight: .medium))
                        .foregroundStyle(iconTint)
                        .frame(width: 12)

                    Text(node.thread.name)
                        .font(.burin(BurinFontSize.body, weight: isSelected ? .semibold : .regular))
                        .foregroundColor(isSelected ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if let label = HarnDebugThreadPresenter.statusLabel(for: node.thread) {
                        DebugThreadStatusPill(label: label, tint: statusTint)
                    }

                    if let detail = HarnDebugThreadPresenter.detailText(
                        for: node.thread,
                        eventDate: eventDates[node.thread.id],
                        now: Date()
                    ) {
                        Text(detail)
                            .font(.burin(BurinFontSize.caption))
                            .foregroundColor(.secondary.opacity(0.75))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .plainButtonHover()
            .accessibilityLabel(accessibilityLabel)

            ForEach(node.children) { child in
                DebugThreadTreeRow(
                    node: child,
                    depth: depth + 1,
                    selectedThreadId: selectedThreadId,
                    eventDates: eventDates,
                    onSelect: onSelect
                )
            }
        }
    }

    private var isSelected: Bool {
        node.thread.id == selectedThreadId
    }

    private var iconTint: Color {
        if isSelected {
            return .yellow
        }
        if HarnDebugThreadPresenter.isDrainThread(node.thread) {
            return .orange
        }
        return statusTint
    }

    private var statusTint: Color {
        switch HarnDebugThreadPresenter.normalizedStatus(for: node.thread) {
        case "running", "progressed":
            return .green
        case "suspended", "paused", "waiting", "awaiting_input":
            return .orange
        case "failed":
            return .red
        case "completed", "cancelled", "closed", "exited":
            return .secondary
        default:
            return HarnDebugThreadPresenter.isDrainThread(node.thread) ? .orange : .secondary
        }
    }

    private var accessibilityLabel: String {
        var parts = [node.thread.name]
        if let status = HarnDebugThreadPresenter.statusLabel(for: node.thread) {
            parts.append(status.lowercased())
        }
        if let reason = node.thread.suspendReason, !reason.isEmpty {
            parts.append(reason)
        }
        return parts.joined(separator: ", ")
    }
}

private struct DebugThreadStatusPill: View {
    let label: String
    let tint: Color

    var body: some View {
        Text(label)
            .font(.system(size: 8, weight: .semibold, design: .monospaced))
            .foregroundStyle(tint)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(tint.opacity(0.14), in: Capsule())
            .overlay {
                Capsule()
                    .stroke(tint.opacity(0.35), lineWidth: 0.5)
            }
    }
}
