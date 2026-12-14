// Shared product action styling for welcome actions and inline remedies.

import SwiftUI

struct BurinActionButton: View {
    let title: String
    var systemImage: String?
    var isProminent = false
    var isCompact = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.burin(isCompact ? BurinFontSize.bodyLarge : BurinFontSize.subheadline))
                }
                Text(title)
                    .font(.burin(
                        isCompact ? BurinFontSize.bodyLarge : BurinFontSize.subheadline,
                        weight: .medium
                    ))
                    // Side-by-side actions keep one height: a long title
                    // truncates instead of wrapping to a second line.
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .foregroundColor(isProminent ? .white : BurinColors.accent)
            .padding(.horizontal, isCompact ? 10 : 16)
            .padding(.vertical, isCompact ? 5 : 8)
            .background(
                RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                    .fill(isProminent ? BurinColors.accent : BurinColors.accentOverlay)
            )
            .overlay(
                RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                    .stroke(isProminent ? Color.clear : BurinColors.accent.opacity(0.55), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovered && !isCompact ? 1.02 : 1)
        .shadow(
            color: isHovered ? BurinColors.accent.opacity(isProminent ? 0.28 : 0.16) : .clear,
            radius: isCompact ? 4 : (isProminent ? 12 : 8),
            y: isCompact ? 1 : (isProminent ? 4 : 3)
        )
        .animation(.easeOut(duration: 0.14), value: isHovered)
        .onHover { isHovered = $0 }
    }
}
