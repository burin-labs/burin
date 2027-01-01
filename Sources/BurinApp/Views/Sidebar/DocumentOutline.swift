import Combine
import Foundation
import LSPClient
import Observation

/// One line of the outline. Holds what the line draws and nothing that an edit
/// elsewhere in the file changes, so adding a line of text redraws no row.
struct OutlineRow: Identifiable, Equatable, Sendable {
    let id: Int
    let name: String
    let kind: Int
    let depth: Int
    let hasChildren: Bool
    let isExpanded: Bool
}

/// Numbers symbols so that a symbol keeps its number while lines move around it.
///
/// A symbol is known by its name, its kind, its parent, and which one it is
/// among siblings alike in all three.
struct OutlineIdentifiers: Sendable {
    private struct Key: Hashable {
        let parent: Int
        let name: String
        let kind: Int
        let occurrence: Int
    }

    private var known: [Key: Int] = [:]
    private var next: Int

    init(startingAt first: Int = 0) { next = first }

    fileprivate mutating func id(parent: Int, name: String, kind: Int, occurrence: Int) -> Int {
        let key = Key(parent: parent, name: name, kind: kind, occurrence: occurrence)
        if let id = known[key] { return id }
        known[key] = next
        next += 1
        return next - 1
    }
}

/// A file's symbols in document order, with their lines kept apart from the rest.
struct OutlineContent: Sendable {
    private struct Symbol: Sendable {
        let id: Int
        let name: String
        let kind: Int
        let depth: Int
        /// The index after its last descendant.
        var end: Int
    }

    private var symbols: [Symbol] = []
    // 0-based, one per symbol.
    private var firstLines: [Int] = []
    private var lastLines: [Int] = []
    private var nameLines: [Int] = []

    init() {}

    init(_ tree: [LSPDocumentSymbol], identifiers: inout OutlineIdentifiers) {
        add(tree, parent: -1, depth: 0, identifiers: &identifiers)
    }

    private struct Alike: Hashable {
        let name: String
        let kind: Int
    }

    private mutating func add(
        _ tree: [LSPDocumentSymbol], parent: Int, depth: Int, identifiers: inout OutlineIdentifiers
    ) {
        var seen: [Alike: Int] = [:]
        for symbol in tree {
            let alike = Alike(name: symbol.name, kind: symbol.kind)
            let occurrence = seen[alike, default: 0]
            seen[alike] = occurrence + 1
            let id = identifiers.id(parent: parent, name: symbol.name, kind: symbol.kind, occurrence: occurrence)
            let index = symbols.count
            symbols.append(Symbol(id: id, name: symbol.name, kind: symbol.kind, depth: depth, end: index + 1))
            firstLines.append(symbol.range.start.line)
            lastLines.append(symbol.range.end.line)
            nameLines.append(symbol.selectionRange.start.line)
            add(symbol.children, parent: id, depth: depth + 1, identifiers: &identifiers)
            symbols[index].end = symbols.count
        }
    }

    var isEmpty: Bool { symbols.isEmpty }

    /// The symbols to list, without the descendants of `collapsed`.
    func rows(collapsed: Set<Int>) -> [OutlineRow] {
        var rows: [OutlineRow] = []
        var index = 0
        while index < symbols.count {
            let symbol = symbols[index]
            let isExpanded = !collapsed.contains(symbol.id)
            rows.append(OutlineRow(
                id: symbol.id, name: symbol.name, kind: symbol.kind, depth: symbol.depth,
                hasChildren: symbol.end > index + 1, isExpanded: isExpanded
            ))
            index = isExpanded ? index + 1 : symbol.end
        }
        return rows
    }

    /// Listed symbols around a 0-based line, and the deepest of them.
    func listed(around line: Int, collapsed: Set<Int>) -> (all: Set<Int>, deepest: Int?) {
        var all: Set<Int> = []
        var deepest: (id: Int, depth: Int)?
        var index = 0
        while index < symbols.count {
            if firstLines[index] <= line, line <= lastLines[index] {
                let symbol = symbols[index]
                all.insert(symbol.id)
                if symbol.depth >= (deepest?.depth ?? 0) { deepest = (symbol.id, symbol.depth) }
            }
            index = !collapsed.isEmpty && collapsed.contains(symbols[index].id) ? symbols[index].end : index + 1
        }
        return (all, deepest?.id)
    }

    /// The smallest symbol around a 0-based line, listed or not.
    func smallest(around line: Int) -> OutlineScope? {
        var best: (index: Int, size: Int)?
        for index in symbols.indices where firstLines[index] <= line && line <= lastLines[index] {
            let size = lastLines[index] - firstLines[index]
            if size < best?.size ?? .max { best = (index, size) }
        }
        return best.map { OutlineScope(name: symbols[$0.index].name, kind: symbols[$0.index].kind) }
    }

    func nameLine(of id: Int) -> Int? {
        symbols.firstIndex { $0.id == id }.map { nameLines[$0] }
    }

    /// Moves what lies below a 0-based `line` after `count` lines were added there,
    /// or removed if negative.
    mutating func shift(below line: Int, by count: Int) {
        for index in symbols.indices where lastLines[index] > line {
            lastLines[index] = max(line, lastLines[index] + count)
            if firstLines[index] > line { firstLines[index] = max(line, firstLines[index] + count) }
            if nameLines[index] > line { nameLines[index] = max(line, nameLines[index] + count) }
        }
    }
}

struct OutlineScope: Equatable, Sendable {
    let name: String
    let kind: Int
}

/// Whether the caret is in a row's symbol. One per row that has been drawn, so
/// moving the caret redraws only the rows it enters and leaves.
@MainActor
@Observable
final class OutlineHighlight {
    fileprivate(set) var isActive: Bool

    fileprivate init(isActive: Bool) { self.isActive = isActive }
}

/// The symbols of the file on screen, for the outline and the breadcrumbs.
///
/// It asks the language server when a file is shown and each time
/// `editorTextSettled` says the server has newer text. In between it moves the
/// symbols' lines along with the text itself.
@MainActor
@Observable
final class DocumentOutline {
    typealias Load = @MainActor (String) async -> [LSPDocumentSymbol]

    private(set) var hasSymbols = false
    /// Empty while no list shows them.
    private(set) var rows: [OutlineRow] = []
    /// The deepest listed row around the caret.
    private(set) var currentRow: Int?

    /// Sent when `scope` changes.
    @ObservationIgnored let scopeChanged = PassthroughSubject<Void, Never>()
    /// The smallest symbol around the caret.
    @ObservationIgnored private(set) var scope: OutlineScope?

    @ObservationIgnored private(set) var path: String?
    @ObservationIgnored private var line = 1
    @ObservationIgnored private var symbols = OutlineContent()
    @ObservationIgnored private var identifiers = OutlineIdentifiers()
    @ObservationIgnored private var collapsed: Set<Int> = []
    @ObservationIgnored private var active: Set<Int> = []
    @ObservationIgnored private var highlights: [Int: OutlineHighlight] = [:]
    /// Lists on screen. A new one can appear before the one it replaces goes.
    @ObservationIgnored private var lists = 0

    /// Counts edits, so an answer about older text is recognised.
    @ObservationIgnored private var version = 0
    @ObservationIgnored private var request: Task<Void, Never>?
    @ObservationIgnored private var answeredAt: ContinuousClock.Instant?
    /// Asks again after an empty answer, a few times and ever later.
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var retries = 0
    private static let mostRetries = 6

    /// What was shown for recently shown files, so going back to one shows its
    /// outline at once and as it was left.
    private struct Kept {
        let path: String
        let symbols: OutlineContent
        let identifiers: OutlineIdentifiers
        let collapsed: Set<Int>
    }
    @ObservationIgnored private var kept: [Kept] = []
    private static let keptFiles = 10
    /// Keeps the numbers of two files apart, so no row passes for another file's.
    @ObservationIgnored private var filesShown = 0

    @ObservationIgnored private let load: Load
    @ObservationIgnored private let openingDelay: Duration
    @ObservationIgnored private let emptyRetryInterval: Duration

    /// - Parameters:
    ///   - openingDelay: How long a file stays on screen before it is asked about,
    ///     so stepping through tabs asks nothing.
    ///   - emptyRetryInterval: A server that is still indexing answers with nothing.
    ///     After this long it is asked again, then after twice as long, and so on.
    ///     Moving the caret asks it at once if this long has passed.
    init(
        openingDelay: Duration = .milliseconds(300),
        emptyRetryInterval: Duration = .seconds(2),
        load: @escaping Load = { await LSPManager.shared.documentSymbolsHierarchical(path: $0) }
    ) {
        self.openingDelay = openingDelay
        self.emptyRetryInterval = emptyRetryInterval
        self.load = load
    }

    // MARK: - What happens in the editor

    func show(_ newPath: String?) {
        guard newPath != path else { return }
        if let path, !symbols.isEmpty {
            kept.append(Kept(path: path, symbols: symbols, identifiers: identifiers, collapsed: collapsed))
            if kept.count > Self.keptFiles { kept.removeFirst() }
        }
        path = newPath
        version += 1
        answeredAt = nil
        highlights = [:]
        active = []
        if let index = kept.firstIndex(where: { $0.path == newPath }) {
            let file = kept.remove(at: index)
            (symbols, identifiers, collapsed) = (file.symbols, file.identifiers, file.collapsed)
        } else {
            filesShown += 1
            (symbols, identifiers, collapsed) = (OutlineContent(), OutlineIdentifiers(startingAt: filesShown << 32), [])
        }
        listSymbols()
        request?.cancel()
        retry?.cancel()
        retries = 0
        if newPath != nil { ask(after: openingDelay) }
    }

    /// - Parameters:
    ///   - editedLine: The first line the edit touched, 0-based.
    ///   - lineDelta: How many lines it added. Both are nil when one report covers
    ///     several edits; the lines then wait for the next answer.
    func textChanged(in changedPath: String, editedLine: Int?, lineDelta: Int?) {
        guard changedPath == path else {
            kept.removeAll { $0.path == changedPath }
            return
        }
        version += 1
        guard let editedLine, let lineDelta, lineDelta != 0 else { return }
        symbols.shift(below: editedLine, by: lineDelta)
        followCaret()
    }

    func textSettled(in settledPath: String) {
        if settledPath == path { ask() }
    }

    func moveCaret(toLine newLine: Int) {
        if symbols.isEmpty, let answeredAt, answeredAt.duration(to: .now) > emptyRetryInterval { ask() }
        guard newLine != line else { return }
        line = newLine
        followCaret()
    }

    // MARK: - What the outline does

    func listAppeared() {
        lists += 1
        if lists == 1 { listSymbols() }
    }

    func listDisappeared() {
        lists -= 1
        if lists == 0 { listSymbols() }
    }

    func toggle(_ id: Int) {
        collapsed.formSymmetricDifference([id])
        listSymbols()
    }

    @ObservationIgnored var didJump: ((String) -> Void)?

    func jump(to id: Int) {
        guard let path, let line = symbols.nameLine(of: id) else { return }
        let target: [String: Any] = ["line": line + 1, "filePath": path]
        NotificationCenter.default.post(name: .editorScrollToLine, object: nil, userInfo: target)
        NotificationCenter.default.post(name: .editorFlashLine, object: nil, userInfo: target)
        didJump?(path)
    }

    func highlight(for id: Int) -> OutlineHighlight {
        if let known = highlights[id] { return known }
        let highlight = OutlineHighlight(isActive: active.contains(id))
        highlights[id] = highlight
        return highlight
    }

    // MARK: - Asking and following

    private func ask(after delay: Duration = .zero) {
        guard let path else { return }
        request?.cancel()
        retry?.cancel()
        answeredAt = nil
        let asked = version
        request = Task { [load] in
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return }
            }
            let answer = await load(path)
            guard !Task.isCancelled, asked == version else { return }
            let (known, collapsed, shown, isListed) = (identifiers, collapsed, rows, lists > 0)
            // A large file has thousands of symbols.
            let built = await Task.detached(priority: .userInitiated) {
                var identifiers = known
                let symbols = OutlineContent(answer, identifiers: &identifiers)
                let rows = isListed ? symbols.rows(collapsed: collapsed) : []
                return (symbols: symbols, identifiers: identifiers, rows: rows, isSame: rows == shown)
            }.value
            guard !Task.isCancelled, asked == version else { return }
            symbols = built.symbols
            identifiers = built.identifiers
            answeredAt = .now
            if symbols.isEmpty { askAgainLater() } else { retries = 0 }
            if collapsed != self.collapsed || isListed != (lists > 0) {
                listSymbols()
            } else {
                listSymbols(built.isSame ? rows : built.rows)
            }
        }
    }

    /// Nothing announces that a server has finished indexing.
    private func askAgainLater() {
        guard retries < Self.mostRetries else { return }
        let delay = emptyRetryInterval * (1 << retries)
        retries += 1
        retry = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.ask()
        }
    }

    /// Shows the current symbols, whose rows may have been built already.
    private func listSymbols(_ built: [OutlineRow]? = nil) {
        if hasSymbols == symbols.isEmpty { hasSymbols.toggle() }
        let new = built ?? (lists > 0 ? symbols.rows(collapsed: collapsed) : [])
        if new != rows { rows = new }
        followCaret()
    }

    private func followCaret() {
        let around = lists > 0 ? symbols.listed(around: line - 1, collapsed: collapsed) : (all: [], deepest: nil)
        for id in active.subtracting(around.all) { highlights[id]?.isActive = false }
        for id in around.all.subtracting(active) { highlights[id]?.isActive = true }
        active = around.all
        if currentRow != around.deepest { currentRow = around.deepest }

        let newScope = symbols.smallest(around: line - 1)
        guard newScope != scope else { return }
        scope = newScope
        scopeChanged.send()
    }
}
