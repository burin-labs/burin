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

/// Stops a parent's redraw at `content` until `inputs` change.
///
/// A pane built with closures or bindings never compares equal, so every redraw
/// of the window would redraw it. `inputs` names what the pane takes from the
/// window by value. Everything else must reach it through objects it observes
/// or bindings, which keep working without the parent. Text size is always an
/// input: fonts read it from user defaults, which no view observes.
struct RedrawBoundary<Inputs: Equatable & Sendable, Content: View>: View, Equatable {
    let inputs: Inputs
    private let textSizes = BurinFontScaleArea.allCases.map { BurinUIFontScale.integerAdjustment(for: $0) }
    let content: Content

    init(inputs: Inputs, @ViewBuilder content: () -> Content) {
        self.inputs = inputs
        self.content = content()
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.inputs == rhs.inputs && lhs.textSizes == rhs.textSizes
    }

    var body: some View { content }
}

/// Redraws only its content when the window shows another file. A view that reads
/// `SelectedFile.path` in its own body redraws everything in it.
struct FollowingFile<Content: View>: View {
    let selection: SelectedFile
    @ViewBuilder let content: (String?) -> Content

    var body: some View { content(selection.path) }
}

/// For a view the person chooses a file in. Making a binding reads its value, so
/// one made in the window's body would redraw the window for every file.
struct ChoosingFile<Content: View>: View {
    let selection: SelectedFile
    var isFromClosingField = false
    @ViewBuilder let content: (Binding<String?>) -> Content

    var body: some View {
        content(Binding { selection.path } set: { selection.open($0, isFromClosingField: isFromClosingField) })
    }
}

extension View {
    /// `onChange(of:)` for the file the window shows, without redrawing the caller.
    func onFileChange(in selection: SelectedFile, perform action: @escaping (String?, String?) -> Void) -> some View {
        modifier(FileChangeModifier(selection: selection, action: action))
    }
}

private struct FileChangeModifier: ViewModifier {
    let selection: SelectedFile
    let action: (String?, String?) -> Void

    func body(content: Content) -> some View { content.onChange(of: selection.path, action) }
}

/// Counts how often view bodies run, in debug builds only, so a test can assert
/// that an event leaves a pane alone.
@MainActor
enum BodyCounts {
    #if DEBUG
    private(set) static var counts: [String: Int] = [:]
    #endif

    static func note<V: View>(_ view: V.Type) {
        #if DEBUG
        counts[String(describing: view), default: 0] += 1
        #endif
    }
}
