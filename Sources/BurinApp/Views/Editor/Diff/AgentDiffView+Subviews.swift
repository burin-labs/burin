//
//  AgentDiffView+Subviews.swift
//  burin
//

import SwiftUI

// MARK: - AgentChangeSummaryView

/// Compact, read-only summary of an agent's changes shown in the chat
/// transcript. It is a transcript artifact, not a review control: acting on the
/// changes happens in the unified review surface (`UnifiedDiffReviewView`),
/// reachable from the status bar, the in-editor banner, or auto-presented after
/// a turn in modal review style.
struct AgentChangeSummaryView: View {
    let entry: ChatEntry
    let changes: [FileChange]
    @State var isExpanded = false

    init(entry: ChatEntry) {
        self.entry = entry
        self.changes = entry.fileChanges
    }

    var body: some View {
        if changes.isEmpty {
            fallbackSummaryView
        } else {
            compactSummaryView
        }
    }

    // MARK: - Compact Summary (Inline mode)

    private var compactSummaryView: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header row — always visible
            HStack(spacing: 6) {
                                Button(action: { withAnimation(.easeInOut(duration: 0.15)) { isExpanded.toggle() } }, label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.burin(BurinFontSize.micro))
                        .foregroundColor(.secondary)
                        .frame(width: 10)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .accessibilityLabel(isExpanded ? L10n.AgentDiff.collapseSummary : L10n.AgentDiff.expandSummary)

                Image(systemName: "doc.on.doc.fill")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(reviewAccent)

                Text(L10n.AgentDiff.changes)
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                    .foregroundColor(.primary)

                Text(L10n.AgentDiff.fileCount(changes.count))
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)

                Spacer()

                // Aggregate stats
                let stats = DiffStats.aggregateSummary(changes: changes)
                HStack(spacing: 4) {
                    if stats.totalAdditions > 0 {
                        Text("+\(stats.totalAdditions)")
                            .font(.burin(BurinFontSize.caption, weight: .bold))
                            .foregroundColor(BurinColors.diffAddedStrong)
                    }
                    if stats.totalDeletions > 0 {
                        Text("-\(stats.totalDeletions)")
                            .font(.burin(BurinFontSize.caption, weight: .bold))
                            .foregroundColor(BurinColors.diffRemovedStrong)
                    }
                }

                // Status badge
                statusBadge
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(BurinColors.accentWash)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.15)) { isExpanded.toggle() }
            }

            // Expanded file list
            if isExpanded {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(changes.indices, id: \.self) { index in
                        compactFileRow(changes[index])
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }
        }
        .background(Color(.controlBackgroundColor).opacity(0.3))
        .continuousCornerRadius(BurinCornerRadius.lg)
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.lg, style: .continuous)
                .stroke(BurinColors.border, lineWidth: 1)
        )
    }

    private func compactFileRow(_ change: FileChange) -> some View {
        HStack(spacing: 4) {
            Image(systemName: fileIcon(for: change.filePath))
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.orange)

            Text(change.fileName)
                .font(.burin(BurinFontSize.label, weight: .medium))
                .foregroundColor(.primary)
                .lineLimit(1)

            Spacer()

            let summary = DiffStats.summary(
                oldText: change.oldContent,
                newText: change.newContent,
                filePath: change.filePath
            )

            if summary.additions > 0 {
                Text("+\(summary.additions)")
                    .font(.burin(BurinFontSize.caption, weight: .bold))
                    .foregroundColor(BurinColors.diffAddedStrong)
            }
            if summary.deletions > 0 {
                Text("-\(summary.deletions)")
                    .font(.burin(BurinFontSize.caption, weight: .bold))
                    .foregroundColor(BurinColors.diffRemovedStrong)
            }

            // Per-file status
            switch change.status {
            case .pending:
                EmptyView()
            case .accepted:
                Image(systemName: "checkmark.circle.fill")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.green)
            case .rejected:
                Image(systemName: "xmark.circle.fill")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.red)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private var statusBadge: some View {
        let pendingCount = changes.filter { $0.status == .pending }.count
        let acceptedCount = changes.filter { $0.status == .accepted }.count

        if pendingCount == 0 && acceptedCount == changes.count {
            Text(L10n.AgentDiff.applied)
                .font(.burin(BurinFontSize.micro, weight: .bold))
                .foregroundColor(.green)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(BurinColors.diffAdded)
                .continuousCornerRadius(BurinCornerRadius.xs)
        } else if pendingCount == 0 {
            Text(L10n.AgentDiff.resolved)
                .font(.burin(BurinFontSize.micro, weight: .bold))
                .foregroundColor(.secondary)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(BurinColors.surfaceSubtle)
                .continuousCornerRadius(BurinCornerRadius.xs)
        } else {
            Text(L10n.AgentDiff.reviewInEditor)
                .font(.burin(BurinFontSize.micro, weight: .medium))
                .foregroundColor(reviewAccent)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(reviewAccent.opacity(0.1))
                .continuousCornerRadius(BurinCornerRadius.xs)
        }
    }

}
