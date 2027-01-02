//
//  DiffPreviewView+HunkViews.swift
//  burin
//
//  In-editor agent-edits bar. The full review experience lives in the
//  unified review surface (`UnifiedDiffReviewView`); this bar is the
//  in-context affordance shown above a file the agent changed this turn.
//

import Foundation
import SwiftUI

// MARK: - Agent Edits Bar (shown in editor area)

/// One line above the editor, at any editor width. Edits held for review
/// show Review, Reject, and Accept; edits kept by the default review style
/// show a quiet Review and Undo.
struct PendingEditsBanner: View {
    let filePath: String
    @ObservedObject var editsManager: PendingEditsManager

    private var pendingForFile: [PendingEdit] {
        editsManager.pendingEdits.filter { $0.filePath == filePath && $0.status == .pending }
    }

    private var keptForFile: [PendingEdit] {
        editsManager.pendingEdits.filter {
            $0.filePath == filePath && $0.status == .accepted && $0.keptWithoutReview
        }
    }

    var body: some View {
        if !pendingForFile.isEmpty {
            bar(
                title: L10n.AgentDiff.pendingChanges(pendingForFile.reduce(0) { $0 + $1.pendingHunkCount }),
                edits: pendingForFile,
                quiet: false
            ) {
                compactButton(L10n.AgentDiff.rejectAll, systemImage: "xmark", fill: BurinColors.diffRejectFill) {
                    for edit in pendingForFile.reversed() { editsManager.rejectEdit(id: edit.id) }
                }
                compactButton(L10n.AgentDiff.acceptAll, systemImage: "checkmark", fill: BurinColors.reasoning) {
                    for edit in pendingForFile { editsManager.acceptEdit(id: edit.id) }
                }
            }
        } else if !keptForFile.isEmpty {
            bar(title: L10n.AgentDiff.agentChanges, edits: keptForFile, quiet: true) {
                textButton(L10n.AgentDiff.undo) {
                    // Newest first, so each revert restores the content the
                    // next-older edit started from.
                    for edit in keptForFile.reversed() { editsManager.rejectEdit(id: edit.id) }
                }
            }
        }
    }

    private func bar<Actions: View>(
        title: String,
        edits: [PendingEdit],
        quiet: Bool,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        let additions = edits.reduce(0) { $0 + $1.totalAdditions }
        let deletions = edits.reduce(0) { $0 + $1.totalDeletions }
        let title = edits.compactMap(\.refusal).first ?? title
        return HStack(alignment: .center, spacing: 8) {
            Image(systemName: quiet ? "pencil" : "pencil.circle.fill")
                .foregroundColor(quiet ? .secondary : BurinColors.reasoning)
                .font(.burin(BurinFontSize.label))
                .accessibilityHidden(true)

            Text(title)
                .font(.burin(BurinFontSize.label, weight: .medium))
                .foregroundColor(quiet ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(-1)
                .help(title)

            if additions > 0 {
                Text("+\(additions)")
                    .font(.burin(BurinFontSize.label, weight: .bold))
                    .foregroundColor(BurinColors.diffAddedStrong)
                    .fixedSize()
            }
            if deletions > 0 {
                Text("-\(deletions)")
                    .font(.burin(BurinFontSize.label, weight: .bold))
                    .foregroundColor(BurinColors.diffRemovedStrong)
                    .fixedSize()
            }

            Spacer(minLength: 4)

            textButton(quiet ? L10n.AgentDiff.review : L10n.AgentDiff.reviewChanges) {
                NotificationCenter.default.post(name: .openAgentReview, object: nil)
            }
            .accessibilityHint("Open the unified review surface for all pending changes")

            actions()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(quiet ? BurinColors.surfaceSubtle : BurinColors.reasoningSubtle)
    }

    private func textButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.burin(BurinFontSize.label, weight: .medium))
                .foregroundColor(BurinColors.reasoning)
                .lineLimit(1)
                .fixedSize()
        }
        .buttonStyle(.plain)
        .plainButtonHover()
        .accessibilityLabel(title)
    }

    private func compactButton(
        _ title: String,
        systemImage: String,
        fill: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.burin(BurinFontSize.micro))
                Text(title)
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .lineLimit(1)
            }
            .fixedSize()
            .foregroundColor(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(fill)
            .continuousCornerRadius(BurinCornerRadius.sm)
        }
        .buttonStyle(.plain)
        .plainButtonHover()
        .accessibilityLabel(title)
    }
}
