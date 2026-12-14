import SwiftUI

/// The one bordered action-button chrome for the IDE. Call sites pick a role
/// (`.burinPrimary`, `.burinStandard`, `.burinDestructive`) and a
/// `.controlSize`; they never reach for the system `.bordered` styles, which
/// `lint:swift` rejects outside this directory.
struct BurinButtonStyle: ButtonStyle {
    enum Role: Sendable {
        case primary
        case standard
        case destructive
    }

    let role: Role
    @Environment(\.controlSize) private var controlSize
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let isCompact = controlSize == .small || controlSize == .mini
        let shape = RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
        configuration.label
            .font(.burin(isCompact ? BurinFontSize.bodyLarge : BurinFontSize.subheadline, weight: .medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, isCompact ? BurinControlTokens.buttonCompactHorizontalInset : BurinControlTokens.buttonHorizontalInset)
            .padding(.vertical, isCompact ? BurinControlTokens.buttonCompactVerticalInset : BurinControlTokens.buttonVerticalInset)
            .background(shape.fill(fill(pressed: configuration.isPressed)))
            .overlay(shape.stroke(stroke, lineWidth: BurinControlTokens.borderWidth))
            .contentShape(shape)
            .opacity(isEnabled ? 1 : BurinControlTokens.disabledOpacity)
    }

    private var foreground: Color {
        switch role {
        case .primary: .white
        case .standard: .primary
        case .destructive: BurinColors.danger
        }
    }

    private func fill(pressed: Bool) -> Color {
        switch role {
        case .primary: BurinColors.accent.opacity(pressed ? BurinControlTokens.buttonPressedOpacity : 1)
        case .standard: pressed ? BurinColors.hoverFill : BurinColors.hoverFill.opacity(BurinControlTokens.standardFillOpacity)
        case .destructive: BurinColors.danger.opacity(pressed ? BurinControlTokens.destructivePressedOpacity : BurinControlTokens.destructiveFillOpacity)
        }
    }

    private var stroke: Color {
        switch role {
        case .primary: .clear
        case .standard: BurinColors.border
        case .destructive: BurinColors.danger.opacity(BurinControlTokens.destructiveBorderOpacity)
        }
    }
}

extension ButtonStyle where Self == BurinButtonStyle {
    static var burinPrimary: BurinButtonStyle { BurinButtonStyle(role: .primary) }
    static var burinStandard: BurinButtonStyle { BurinButtonStyle(role: .standard) }
    static var burinDestructive: BurinButtonStyle { BurinButtonStyle(role: .destructive) }
}
