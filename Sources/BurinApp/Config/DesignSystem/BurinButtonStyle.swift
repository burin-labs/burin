import SwiftUI

/// The one action-button chrome for the IDE. Call sites pick a role
/// (`.burinPrimary`, `.burinStandard`, `.burinDestructive`) and a
/// `.controlSize`; they never reach for the system `.bordered` styles, which
/// `lint:swift` rejects outside this directory. Every role shows hover, press,
/// keyboard focus, and disabled the same way.
struct BurinButtonStyle: ButtonStyle {
    enum Role: Equatable, Sendable {
        case primary
        case standard
        case destructive
        /// Workbench utility actions: no fill or outline until the pointer arrives.
        case quiet(isSelected: Bool)
    }

    let role: Role

    func makeBody(configuration: Configuration) -> some View {
        BurinButtonBody(role: role, isPressed: configuration.isPressed, label: configuration.label)
    }
}

extension ButtonStyle where Self == BurinButtonStyle {
    static var burinPrimary: BurinButtonStyle { BurinButtonStyle(role: .primary) }
    static var burinStandard: BurinButtonStyle { BurinButtonStyle(role: .standard) }
    static var burinDestructive: BurinButtonStyle { BurinButtonStyle(role: .destructive) }
}

/// What the pointer and keyboard are doing to a button right now.
struct BurinButtonInteraction: Equatable {
    var isHovered = false
    var isPressed = false
    var isFocused = false
    var isEnabled = true
}

/// Reads the live interaction and hands it to the chrome.
private struct BurinButtonBody<Label: View>: View {
    let role: BurinButtonStyle.Role
    let isPressed: Bool
    let label: Label

    @Environment(\.controlSize) private var controlSize
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @State private var isHovered = false

    var body: some View {
        let interaction = BurinButtonInteraction(
            isHovered: isHovered && isEnabled, isPressed: isPressed, isFocused: isFocused, isEnabled: isEnabled
        )
        BurinButtonChrome(
            role: role,
            interaction: interaction,
            isCompact: controlSize == .small || controlSize == .mini
        ) { label }
            .animation(BurinMotion.quick, value: interaction)
            .onHover { isHovered = $0 }
    }
}

/// Draws one role in one interaction state.
struct BurinButtonChrome<Label: View>: View {
    let role: BurinButtonStyle.Role
    let interaction: BurinButtonInteraction
    var isCompact = false
    @ViewBuilder let label: Label

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
        label
            .font(.burin(isCompact || isQuiet ? BurinFontSize.bodyLarge : BurinFontSize.subheadline, weight: .medium))
            .foregroundStyle(foreground)
            .padding(insets)
            .background(shape.fill(fill))
            .overlay(shape.stroke(stroke, lineWidth: BurinControlTokens.borderWidth))
            .burinFocusRing(interaction.isFocused)
            .contentShape(shape)
            .opacity(interaction.isEnabled ? 1 : disabledOpacity)
    }

    private var isQuiet: Bool {
        if case .quiet = role { return true }
        return false
    }

    private var insets: EdgeInsets {
        let horizontal: CGFloat
        let vertical: CGFloat
        if isQuiet {
            horizontal = BurinControlTokens.quietInset
            vertical = BurinControlTokens.quietInset
        } else if isCompact {
            horizontal = BurinControlTokens.buttonCompactHorizontalInset
            vertical = BurinControlTokens.buttonCompactVerticalInset
        } else {
            horizontal = BurinControlTokens.buttonHorizontalInset
            vertical = BurinControlTokens.buttonVerticalInset
        }
        return EdgeInsets(top: vertical, leading: horizontal, bottom: vertical, trailing: horizontal)
    }

    private var disabledOpacity: Double {
        isQuiet ? BurinControlTokens.quietDisabledOpacity : BurinControlTokens.disabledOpacity
    }

    private var foreground: AnyShapeStyle {
        switch role {
        case .primary: AnyShapeStyle(.white)
        case .standard: AnyShapeStyle(.primary)
        case .destructive: AnyShapeStyle(BurinColors.danger)
        // A quiet button keeps the color its call site chose.
        case .quiet: AnyShapeStyle(.foreground)
        }
    }

    private var fill: Color {
        switch role {
        case .primary:
            BurinColors.accent.opacity(level(1, BurinControlTokens.buttonHoverOpacity, BurinControlTokens.buttonPressedOpacity))
        case .standard:
            interaction.isPressed ? BurinColors.surfaceSelected
                : BurinColors.hoverFill.opacity(interaction.isHovered ? 1 : BurinControlTokens.standardFillOpacity)
        case .destructive:
            BurinColors.danger.opacity(level(
                BurinControlTokens.destructiveFillOpacity,
                BurinControlTokens.destructiveHoverOpacity,
                BurinControlTokens.destructivePressedOpacity
            ))
        case .quiet(let isSelected):
            if interaction.isPressed {
                BurinColors.surfaceSelected
            } else if isSelected {
                interaction.isHovered ? BurinColors.accentOverlay : BurinColors.accentSubtle
            } else {
                interaction.isHovered ? BurinColors.hoverFill : BurinColors.hoverFillIdle
            }
        }
    }

    private func level(_ rest: Double, _ hovered: Double, _ pressed: Double) -> Double {
        if interaction.isPressed { return pressed }
        return interaction.isHovered ? hovered : rest
    }

    private var stroke: Color {
        switch role {
        case .primary, .quiet: .clear
        case .standard: BurinColors.border
        case .destructive: BurinColors.danger.opacity(BurinControlTokens.destructiveBorderOpacity)
        }
    }
}

extension View {
    /// The keyboard focus ring for controls that draw their own chrome.
    func burinFocusRing(_ isFocused: Bool) -> some View {
        overlay {
            if isFocused {
                RoundedRectangle(
                    cornerRadius: BurinCornerRadius.md + BurinControlTokens.focusRingWidth, style: .continuous
                )
                .strokeBorder(BurinColors.accent, lineWidth: BurinControlTokens.focusRingWidth)
                // Outside the control with a gap, so it stays visible on an accent fill.
                .padding(-(BurinControlTokens.focusRingWidth + BurinControlTokens.focusRingGap))
            }
        }
    }
}
