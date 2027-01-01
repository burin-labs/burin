import Foundation

/// Where the caret is, for the status bar and the breadcrumbs. They observe
/// it; the window does not, because it changes on every keystroke.
@MainActor
final class EditorCaret: ObservableObject {
    struct Position: Equatable {
        var line = 1
        var column = 1
    }

    @Published private(set) var position = Position()
    /// The symbol and section around the caret.
    @Published private(set) var scope: String?

    /// Saved with the workspace, so each tab reopens where it was.
    var linesByPath: [String: Int] = [:]
    /// Parsed section marks per file, dropped when the file is saved.
    var marksByPath: [String: [(line: Int, name: String)]] = [:]

    var line: Int { position.line }
    var column: Int { position.column }

    func move(toLine line: Int, column: Int, in path: String?) {
        let moved = Position(line: line, column: column)
        if position != moved { position = moved }
        if let path { linesByPath[path] = line }
    }

    func show(scope newScope: String?) {
        if scope != newScope { scope = newScope }
    }

    func rename(_ oldPath: String, to newPath: String) {
        if let line = linesByPath.removeValue(forKey: oldPath) { linesByPath[newPath] = line }
        if let marks = marksByPath.removeValue(forKey: oldPath) { marksByPath[newPath] = marks }
    }
}
