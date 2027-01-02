import AppKit
import SwiftUI

extension View {
    /// Runs `action` once per press, as the button goes down, so that a click
    /// feels instant even where a double click may follow.
    func onPress(perform action: @escaping () -> Void) -> some View {
        modifier(PressGesture(action: action))
    }
}

private struct PressGesture: ViewModifier {
    let action: () -> Void
    /// Goes back to false however the press ends. A drag or a scroll that takes
    /// it over calls no `onEnded`, and a flag cleared there would ignore the next press.
    @GestureState private var hasFired = false

    func body(content: Content) -> some View {
        content.simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !hasFired else { return }
                    action()
                }
                .updating($hasFired) { _, hasFired, _ in hasFired = true }
        )
    }
}
