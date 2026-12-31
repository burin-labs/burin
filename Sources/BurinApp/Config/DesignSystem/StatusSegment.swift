import SwiftUI

/// One status-bar segment: a quietly tinted chip. Adjacent segments are
/// separated by their backgrounds, never by a glyph. The tint is the theme's
/// muted surface role, so it follows light and dark and every theme pack.
/// See `docs/design/separators.md`.
struct StatusSegmentModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, BurinSpacing.xsm)
            .padding(.vertical, BurinSpacing.xxs)
            .background(
                RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                    .fill(BurinColors.surfaceSubtle)
            )
    }
}

extension View {
    /// Draw this view as a status-bar segment.
    func statusSegment() -> some View {
        modifier(StatusSegmentModifier())
    }
}
