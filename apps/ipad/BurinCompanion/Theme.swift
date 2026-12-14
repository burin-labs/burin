import SwiftUI

/// One place for the companion's spacing, sizes, and type scale, so the
/// sidebar, every main pane, and the conversation read as one surface.
enum Theme {
    static let headerHeight: CGFloat = 56
    static let gutter: CGFloat = 12
    static let controlFont: Font = .subheadline
    static let titleFont: Font = .subheadline.weight(.semibold)
    static let captionFont: Font = .caption
    /// The prominent actions floating over a pane (send, make it real).
    static let actionFont: Font = .headline
    static let iconFont: Font = .system(size: 16, weight: .medium)
    /// Square hit area of a header icon button.
    static let controlSize: CGFloat = 44
    static let controlRadius: CGFloat = 8
    static let fieldRadius: CGFloat = 12
    /// The widest a floating note or request field grows.
    static let fieldWidth: CGFloat = 440
    static let paneWidth: CGFloat = 380
    static let minPaneWidth: CGFloat = 280
    static let sketchListWidth: CGFloat = 220
    static let minCanvasWidth: CGFloat = 560
    static let accent = Color.blue
}

/// A compact, borderless icon button used across every header.
struct HeaderIconButton: View {
    let symbol: String
    let label: String
    var isSelected = false
    var role: ButtonRole?
    let action: () -> Void

    var body: some View {
        Button(role: role, action: action) {
            HeaderIcon(symbol: symbol, isSelected: isSelected, tint: role == .destructive ? .red : nil)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// The glyph and selection plate of a header control, shared by buttons and
/// menus so both sit on the same grid.
struct HeaderIcon: View {
    let symbol: String
    var isSelected = false
    var tint: Color?

    var body: some View {
        Image(systemName: symbol)
            .font(Theme.iconFont)
            .frame(width: Theme.controlSize, height: Theme.controlSize)
            .foregroundStyle(tint ?? (isSelected ? Theme.accent : Color.primary))
            .background(isSelected ? Theme.accent.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: Theme.controlRadius))
            .contentShape(Rectangle())
    }
}

/// A vertical hairline between groups of header controls.
struct HeaderSeparator: View {
    var body: some View {
        Divider().frame(height: 22).padding(.horizontal, 4)
    }
}

/// The large floating action at the bottom of a pane: send, make it real.
struct PaneActionButton: View {
    let title: String
    let symbol: String
    var prominent = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(Theme.actionFont)
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
        }
        .modifier(PaneActionStyle(prominent: prominent))
    }
}

private struct PaneActionStyle: ViewModifier {
    let prominent: Bool

    func body(content: Content) -> some View {
        if prominent {
            content
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .clipShape(Capsule())
                .shadow(color: Theme.accent.opacity(0.3), radius: 10, y: 4)
        } else {
            // An opaque plate keeps the bordered tint readable over ink.
            content
                .buttonStyle(.bordered)
                .tint(Theme.accent)
                .background(Color(.systemBackground), in: Capsule())
                .clipShape(Capsule())
        }
    }
}

extension View {
    /// The filled, hairline-bordered style of every free-text field. A field
    /// on a secondary-background pane fills with the primary background.
    func themedField(fill: Color = Color(.secondarySystemBackground)) -> some View {
        font(Theme.controlFont)
            .padding(10)
            .background(fill, in: RoundedRectangle(cornerRadius: Theme.fieldRadius))
            .overlay(RoundedRectangle(cornerRadius: Theme.fieldRadius).stroke(Color(.separator), lineWidth: 0.5))
    }
}

/// Pane tools stay local. Navigation and conversation controls belong to the
/// workbench's native navigation bar, including in compact layouts.
struct PaneHeader<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 6) {
            content
        }
        .padding(.horizontal, Theme.gutter)
        .frame(minHeight: Theme.headerHeight)
    }
}
