import Observation

/// Which file the window shows.
///
/// Only a view that reads `path` in its body redraws when it changes. A
/// `@Binding` would redraw every view that passes it along.
@MainActor
@Observable
final class SelectedFile {
    var path: String?

    init(_ path: String? = nil) { self.path = path }
}
