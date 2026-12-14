//
//  CodeReviewBannerView.swift
//  burin
//
//  Post-commit banner prompting the user to review the current branch.
//

import SwiftUI

struct CodeReviewBannerView: View {
    let branchName: String
    var onReview: () -> Void
    var onDismiss: () -> Void

    @State private var opacity: Double = 0
    @State private var autoDismissTask: Task<Void, Never>?

    var body: some View {
        HStack(spacing: 12) {
            // Purple accent bar
            RoundedRectangle(cornerRadius: 1)
                .fill(reviewAccent)
                .frame(width: 3)

            Image(systemName: "eye.circle")
                .font(.burin(BurinFontSize.headline))
                .foregroundStyle(reviewAccent)

            Text(L10n.ReviewBanner.committedTo)
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundStyle(.secondary)
            + Text(branchName)
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                .foregroundStyle(.primary)
            + Text(L10n.ReviewBanner.reviewSuffix)
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundStyle(.secondary)

            Spacer()

            Button(action: onReview) {
                Text(L10n.ReviewBanner.review)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(reviewAccent)
                    .foregroundStyle(.white)
                    .continuousCornerRadius(BurinCornerRadius.sm)
            }
            .buttonStyle(.plain)
            .plainButtonHover()
            .help(L10n.ReviewBanner.reviewHelp)
            .accessibilityLabel(L10n.ReviewBanner.reviewAccessibility)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .plainButtonHover()
            .help(L10n.ReviewBanner.dismiss)
            .accessibilityLabel(L10n.ReviewBanner.dismiss)
            .accessibilityHint("Hide the branch review reminder")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .continuousCornerRadius(BurinCornerRadius.lg)
        .shadow(color: .black.opacity(0.1), radius: 4, y: 2)
        .opacity(opacity)
        .onAppear {
            withAnimation(.easeIn(duration: 0.2)) {
                opacity = 1
            }
            // Auto-dismiss after 15 seconds
            autoDismissTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                if !Task.isCancelled {
                    withAnimation(.easeOut(duration: 0.3)) {
                        opacity = 0
                    }
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    if !Task.isCancelled {
                        onDismiss()
                    }
                }
            }
        }
        .onDisappear {
            autoDismissTask?.cancel()
        }
    }
}
