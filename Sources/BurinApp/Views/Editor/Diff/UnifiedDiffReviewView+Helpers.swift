//
//  UnifiedDiffReviewView+Helpers.swift
//  burin
//

import SwiftUI

extension UnifiedDiffReviewView {
    // MARK: - Bottom Bar

    var bottomBar: some View {
        HStack(spacing: 12) {
            if pendingCount > 0 {
                Label(L10n.AgentDiff.pending(pendingCount), systemImage: "clock")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            }
            if acceptedCount > 0 {
                Label(L10n.AgentDiff.accepted(acceptedCount), systemImage: "checkmark.circle.fill")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.diffAddedStrong)
            }
            if rejectedCount > 0 {
                Label(L10n.AgentDiff.rejected(rejectedCount), systemImage: "xmark.circle.fill")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.diffRemovedStrong)
            }
            Spacer()
            if hasAnyPending {
                Text(L10n.AgentDiff.keyboardHint)
                    .font(.burin(BurinFontSize.label, design: .monospaced))
                    .foregroundColor(.secondary.opacity(0.7))
                    .accessibilityHidden(true)
            } else {
                Text(L10n.AgentDiff.reviewCarefullyHint)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary.opacity(0.6))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(Color(.windowBackgroundColor))
    }
}
