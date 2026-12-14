//
//  WorkflowInboxBanner.swift
//  burin
//
//  Compact workflow inbox entry point for chat and Agent mode headers.
//

import SwiftUI

struct WorkflowInboxBanner: View {
    let count: Int
    let requiresAttention: Bool
    let action: () -> Void

    private var displayCount: Int {
        min(count, 99)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "tray.full")
                    .font(.burin(BurinFontSize.label, weight: .medium))
                Text("\(displayCount)")
                    .font(.burin(BurinFontSize.label, weight: .semibold))
            }
            .foregroundColor(requiresAttention ? .red : BurinColors.accent)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(requiresAttention ? Color.red.opacity(0.12) : BurinColors.accentWash)
            .continuousCornerRadius(BurinCornerRadius.sm)
        }
        .buttonStyle(.plain)
        .plainButtonHover()
        .help("Workflow notifications: \(count)")
        .accessibilityLabel("Workflow inbox")
        .accessibilityHint("Open workflow inbox")
    }
}
