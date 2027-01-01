import AppKit
import SwiftUI

extension View {
    /// Runs `action` once per press, as the button goes down, so that a click
    /// feels instant even where a double click or a drag may follow.
    /// `onDoubleClick` follows it on the second press of what the system counts as
    /// a double click; SwiftUI's own gesture times the clicks itself and loses slow ones.
    func onPress(perform action: @escaping () -> Void, onDoubleClick: (() -> Void)? = nil) -> some View {
        modifier(PressGesture(action: action, onDoubleClick: onDoubleClick))
    }
}

private struct PressGesture: ViewModifier {
    let action: () -> Void
    let onDoubleClick: (() -> Void)?
    /// Goes back to false however the press ends. A drag or a scroll that takes
    /// it over calls no `onEnded`, and a flag cleared there would ignore the next press.
    @GestureState private var hasFired = false

    func body(content: Content) -> some View {
        content.simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !hasFired else { return }
                    action()
                    if isSecondClick { onDoubleClick?() }
                }
                .updating($hasFired) { _, hasFired, _ in hasFired = true }
        )
    }

    private var isSecondClick: Bool {
        // Asking an event of another kind for its clicks raises an exception.
        guard let event = NSApp.currentEvent, [.leftMouseDown, .leftMouseDragged, .leftMouseUp].contains(event.type) else { return false }
        return event.clickCount == 2
    }
}
