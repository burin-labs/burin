import SwiftUI

/// The one toggle chrome for the IDE. Call sites pick a shape (`.burinSwitch` for a setting that
/// takes effect now, `.burinCheckbox` for a choice in a form or list, `.burinChip` for a
/// pressed/unpressed option in a toolbar) and a `.controlSize`; they never reach for the system
/// `.switch`, `.checkbox`, or `.button` toggle styles, which `lint:swift` rejects outside this
/// directory.
struct BurinToggleStyle: ToggleStyle {
    enum Shape: Sendable {
        case `switch`
        case checkbox
        case chip
    }

    static let offTrackOpacity = 0.22
    static let offEdgeOpacity = 0.55

    let shape: Shape
    @Environment(\.controlSize) private var controlSize
    @Environment(\.isEnabled) private var isEnabled

    private var isCompact: Bool { controlSize == .small || controlSize == .mini }

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            switch shape {
            case .switch:
                HStack(spacing: BurinControlTokens.switchLabelGap) {
                    configuration.label
                        .frame(maxWidth: .infinity, alignment: .leading)
                    track(isOn: configuration.isOn)
                }
            case .checkbox:
                HStack(spacing: BurinControlTokens.checkboxLabelGap) {
                    box(isOn: configuration.isOn)
                    configuration.label
                }
            case .chip:
                chip(configuration)
            }
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : BurinControlTokens.disabledOpacity)
        // The Button wrapper would announce a button; the toggle trait restores switch/checkbox semantics.
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(configuration.isOn ? "On" : "Off")
    }

    private func track(isOn: Bool) -> some View {
        let width = isCompact ? BurinControlTokens.switchCompactWidth : BurinControlTokens.switchWidth
        let height = isCompact ? BurinControlTokens.switchCompactHeight : BurinControlTokens.switchHeight
        return ZStack(alignment: isOn ? .trailing : .leading) {
            // Off is neutral, never a tint of the accent. The edge alone has to
            // stand out from the page, so it is stronger than a hairline border.
            Capsule().fill(isOn ? BurinColors.accent : Color.primary.opacity(BurinToggleStyle.offTrackOpacity))
            Capsule().strokeBorder(
                isOn ? Color.clear : Color.primary.opacity(BurinToggleStyle.offEdgeOpacity),
                lineWidth: BurinControlTokens.borderWidth
            )
            Circle().fill(Color.white)
                .padding(BurinControlTokens.switchThumbInset)
                .shadow(radius: BurinControlTokens.switchThumbShadowRadius, y: BurinControlTokens.switchThumbShadowOffset)
        }
        .frame(width: width, height: height)
        .animation(BurinMotion.quick, value: isOn)
    }

    private func box(isOn: Bool) -> some View {
        let side = isCompact ? BurinControlTokens.checkboxCompactSide : BurinControlTokens.checkboxSide
        let shape = RoundedRectangle(cornerRadius: BurinCornerRadius.xs, style: .continuous)
        return ZStack {
            shape.fill(isOn ? BurinColors.accent : BurinColors.surfaceSubtle)
            shape.stroke(isOn ? Color.clear : BurinColors.border, lineWidth: BurinControlTokens.borderWidth)
            if isOn {
                // A menu marks a chosen toggle itself and takes the first image
                // here for the entry's icon. It doesn't look inside a mask.
                Color.white.mask {
                    Image(systemName: "checkmark")
                        .font(.system(size: side * CGFloat(BurinControlTokens.checkboxGlyphRatio), weight: .bold))
                }
            }
        }
        .frame(width: side, height: side)
    }

    private func chip(_ configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
        return configuration.label
            .font(.burin(isCompact ? BurinFontSize.bodyLarge : BurinFontSize.subheadline, weight: .medium))
            .foregroundStyle(configuration.isOn ? BurinColors.accent : Color.primary)
            .padding(.horizontal, isCompact ? BurinControlTokens.chipCompactHorizontalInset : BurinControlTokens.chipHorizontalInset)
            .padding(.vertical, isCompact ? BurinControlTokens.entryCompactVerticalInset : BurinControlTokens.entryVerticalInset)
            .background(shape.fill(configuration.isOn ? BurinColors.accentSubtle : BurinColors.hoverFill.opacity(BurinControlTokens.chipHoverOpacity)))
            .overlay(shape.stroke(configuration.isOn ? BurinColors.accent.opacity(BurinControlTokens.chipSelectedBorderOpacity) : BurinColors.border, lineWidth: BurinControlTokens.borderWidth))
            .contentShape(shape)
    }
}

extension ToggleStyle where Self == BurinToggleStyle {
    static var burinSwitch: BurinToggleStyle { BurinToggleStyle(shape: .switch) }
    static var burinCheckbox: BurinToggleStyle { BurinToggleStyle(shape: .checkbox) }
    static var burinChip: BurinToggleStyle { BurinToggleStyle(shape: .chip) }
}
