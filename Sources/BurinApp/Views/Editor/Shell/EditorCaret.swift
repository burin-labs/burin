import Foundation
import LSPClient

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
    let symbols = DocumentSymbolCache()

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

/// The active document's symbols, requested once per version of its text
/// instead of once per caret move.
@MainActor
final class DocumentSymbolCache {
    private struct Key: Equatable {
        let path: String
        let version: Int
    }

    private struct Answer {
        let key: Key
        let symbols: [LSPSymbolInfo]
        let at: ContinuousClock.Instant
    }

    private var versions: [String: Int] = [:]
    private var loaded: Answer?
    private var loading: (key: Key, task: Task<[LSPSymbolInfo], Never>)?
    /// A server that is still indexing answers with nothing, so an empty
    /// answer is asked for again after this long.
    private let emptyRetryInterval: Duration

    init(emptyRetryInterval: Duration = .seconds(2)) {
        self.emptyRetryInterval = emptyRetryInterval
    }

    func documentChanged(_ path: String) {
        versions[path, default: 0] += 1
    }

    func symbols(
        for path: String,
        load: @escaping @MainActor (String) async -> [LSPSymbolInfo]
    ) async -> [LSPSymbolInfo] {
        let key = Key(path: path, version: versions[path, default: 0])
        if let loaded, loaded.key == key,
           !loaded.symbols.isEmpty || loaded.at.duration(to: .now) < emptyRetryInterval {
            return loaded.symbols
        }
        if let loading, loading.key == key { return await loading.task.value }

        let task = Task { await load(path) }
        loading = (key, task)
        let symbols = await task.value
        if loading?.key == key {
            loading = nil
            loaded = Answer(key: key, symbols: symbols, at: .now)
        }
        return symbols
    }
}
