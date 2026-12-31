import SwiftUI

/// Redraws only `content` when `object` publishes, so a parent can show one of
/// its values without redrawing itself.
struct Observing<Object: ObservableObject, Content: View>: View {
    @ObservedObject private var object: Object
    private let content: (Object) -> Content

    init(_ object: Object, @ViewBuilder content: @escaping (Object) -> Content) {
        self.object = object
        self.content = content
    }

    var body: some View { content(object) }
}

extension View {
    /// `onChange(of:)` for a value of an object the calling view does not
    /// observe. A plain `onChange` there fires only when something else
    /// happens to redraw the caller.
    func onChange<Object: ObservableObject, Value: Equatable>(
        in object: Object,
        of value: @escaping (Object) -> Value,
        perform action: @escaping (Value) -> Void
    ) -> some View {
        modifier(ObservedValueModifier(object: object, value: value, action: action))
    }
}

private struct ObservedValueModifier<Object: ObservableObject, Value: Equatable>: ViewModifier {
    @ObservedObject var object: Object
    let value: (Object) -> Value
    let action: (Value) -> Void

    func body(content: Content) -> some View {
        content.onChange(of: value(object)) { _, newValue in action(newValue) }
    }
}
