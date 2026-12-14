import SwiftUI

/// Compact workbench actions share type, hit targets, and continuous curves.
struct BurinCompactButtonStyle: ButtonStyle {
    var isSelected = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
            .padding(BurinControlTokens.quietInset)
            .background(
                RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                    .fill(isSelected ? BurinColors.accentSubtle
                          : configuration.isPressed ? BurinColors.hoverFill : .clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous))
            .plainButtonHover()
            .opacity(isEnabled ? 1 : BurinControlTokens.quietDisabledOpacity)
    }
}

/// An icon action cannot omit its name or its explanatory hover information.
struct BurinIconButton: View {
    let title: String
    let systemImage: String
    let help: String
    var tint: Color = .secondary
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .labelStyle(.iconOnly)
                .foregroundStyle(tint)
                .frame(minWidth: BurinControlTokens.iconMinimumSide, minHeight: BurinControlTokens.iconMinimumSide)
        }
        .buttonStyle(BurinCompactButtonStyle())
        .help(help)
        .accessibilityLabel(title)
        .accessibilityHint(help)
    }
}

/// A native-editor tab: compact inside the 38pt header row, one type size and
/// weight in every state so selecting a tab never shifts its neighbours, a
/// quiet neutral fill for the selected tab, and no outline.
struct BurinTabChrome: ViewModifier {
    static let height: CGFloat = 26
    static let closeSide: CGFloat = 16

    let isActive: Bool
    let isHovered: Bool
    let isPreview: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
        let font = Font.burin(BurinFontSize.bodyLarge)
        return content
            .font(isPreview ? font.italic() : font)
            .foregroundStyle(isActive ? Color.primary : BurinColors.textMuted)
            .padding(.leading, BurinSpacing.sm)
            .padding(.trailing, BurinSpacing.xs)
            .frame(height: Self.height)
            .background(shape.fill(isActive ? BurinColors.surfaceSubtle : isHovered ? BurinColors.hoverFill : .clear))
            .contentShape(shape)
    }
}

extension View {
    func burinTabChrome(isActive: Bool, isHovered: Bool = false, isPreview: Bool = false) -> some View {
        modifier(BurinTabChrome(isActive: isActive, isHovered: isHovered, isPreview: isPreview))
    }
}

/// A quiet text control for a row of composer-style options: no resting outline,
/// one label size, and the shared hover tint. Pair it with `.buttonStyle(.plain)`
/// for a button, or `.menuStyle(.button)` and `.menuIndicator(.hidden)` for a menu.
struct BurinQuietChip: ViewModifier {
    /// Tall enough to stay a comfortable target next to the 20pt icon controls.
    static let minimumHeight: CGFloat = 26

    func body(content: Content) -> some View {
        content
            .font(.burin(BurinFontSize.label))
            .foregroundStyle(BurinColors.textMuted)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, BurinSpacing.xsm)
            .frame(minHeight: Self.minimumHeight)
            .contentShape(Rectangle())
            .plainButtonHover()
    }
}

extension View {
    func burinQuietChip() -> some View {
        modifier(BurinQuietChip())
    }
}
