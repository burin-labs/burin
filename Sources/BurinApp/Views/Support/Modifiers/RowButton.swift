import SwiftUI

extension View {
    /// Makes a list row, or the part of it beside other controls, a button.
    /// A tap gesture would reach neither VoiceOver nor the keyboard.
    func rowButton(action: @escaping () -> Void) -> some View {
        Button(action: action) { contentShape(Rectangle()) }
            .buttonStyle(.plain)
    }
}
