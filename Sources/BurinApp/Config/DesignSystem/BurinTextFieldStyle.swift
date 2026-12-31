import SwiftUI

/// The one bordered text-entry chrome for the IDE. Forms use `.textFieldStyle(.burin)` for
/// `TextField` and `SecureField`; `.controlSize` picks the compact metrics. The system
/// `.roundedBorder` style is owned by this directory, and `lint:swift` rejects it elsewhere.
/// Inline editors and search chrome that draw their own container keep `.plain`.
struct BurinTextFieldStyle: TextFieldStyle {
    // SwiftUI's `TextFieldStyle` requirement is underscore-named.
    // swiftlint:disable:next identifier_name
    func _body(configuration: TextField<_Label>) -> some View {
        configuration
            .textFieldStyle(.plain)
            // A grouped form would print the prompt as a second label inside the box.
            .labelsHidden()
            .modifier(BurinTextFieldChrome())
    }
}

private struct BurinTextFieldChrome: ViewModifier {
    @Environment(\.controlSize) private var controlSize
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var isFocused: Bool

    /// A text field style builds this outside the main actor.
    nonisolated init() {}

    func body(content: Content) -> some View {
        let isCompact = controlSize == .small || controlSize == .mini
        let shape = RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
        content
            .focused($isFocused)
            .font(.burin(isCompact ? BurinFontSize.bodyLarge : BurinFontSize.subheadline))
            .padding(.horizontal, isCompact ? BurinControlTokens.fieldCompactHorizontalInset : BurinControlTokens.fieldHorizontalInset)
            .padding(.vertical, isCompact ? BurinControlTokens.entryCompactVerticalInset : BurinControlTokens.entryVerticalInset)
            .background(shape.fill(BurinColors.surfaceSubtle))
            .overlay(shape.stroke(BurinColors.border, lineWidth: BurinControlTokens.borderWidth))
            .burinFocusRing(isFocused)
            .contentShape(shape)
            .opacity(isEnabled ? 1 : BurinControlTokens.disabledOpacity)
    }
}

extension TextFieldStyle where Self == BurinTextFieldStyle {
    static var burin: BurinTextFieldStyle { BurinTextFieldStyle() }
}
