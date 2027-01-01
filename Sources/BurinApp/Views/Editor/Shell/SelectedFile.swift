import Observation

/// Which file the window shows, and its symbols.
///
/// Only a view that reads `path` in its body redraws when it changes. A
/// `@Binding` would redraw every view that passes it along.
@MainActor
@Observable
final class SelectedFile {
    var path: String? {
        didSet { outline.show(path) }
    }

    @ObservationIgnored let outline: DocumentOutline

    init(outline: DocumentOutline = DocumentOutline()) { self.outline = outline }
}
