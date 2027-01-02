//
//  DocumentSyntax.swift
//  BurinApp
//
//  The syntax colors of one open document, from one parse tree that its panes
//  and its minimap share.
//

import BurinCore
import Combine
import Foundation

/// A full parse of a large file takes well over a tenth of a second, so the
/// tree lives on a queue of its own. The main thread waits for it only briefly:
/// a small file, or a keystroke in a large one, has its colors at once, and
/// anything slower is announced through `didCatchUp`.
///
/// The document owns this. A tree takes about 50 bytes for each character, so
/// one that no editor shows is soon freed. When its file is shown again, it has
/// its last colors at once and is parsed meanwhile.
@MainActor
final class DocumentSyntax {
    /// The longest the main thread waits for colors: half a frame at 60 Hz.
    nonisolated static let longestWait: TimeInterval = 0.008

    /// Sent when colors that took too long are ready. Ask again to get them: the
    /// text or the part on screen may have changed, and then they do not fit.
    let didCatchUp = PassthroughSubject<Void, Never>()

    private var isBehind = false
    private var hasTree = false
    private var remembered: Remembered?
    private var answered = Answered()
    /// How long the worker took for the last colors that were new.
    private var lastTime: TimeInterval = 0
    var longestWait: TimeInterval
    private let viewers = NSHashTable<AnyObject>.weakObjects()
    private let worker: Worker
    private let hiddenTime: TimeInterval

    /// `hiddenTime` is how long a tree outlives the last editor that used it.
    /// `pause` is how long nobody types before the whole text is parsed again.
    nonisolated init(
        longestWait: TimeInterval = DocumentSyntax.longestWait, pause: TimeInterval = 0.5,
        hiddenTime: TimeInterval = 1,
        fullParses: DispatchQueue = DispatchQueue(label: "com.burin.code.syntax.full", qos: .utility)
    ) {
        self.longestWait = longestWait
        self.hiddenTime = hiddenTime
        worker = Worker(fullParses: fullParses, pause: pause)
        worker.didStartOver = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.remembered = nil
                    self?.didCatchUp.send()
                }
            }
        }
    }

    deinit { worker.freeTree() }

    /// Starts on a file that `viewer` is about to show.
    func prepare(_ text: String, language: String, viewer: AnyObject) {
        guard MultiLanguageHighlighter.hasHighlighting(for: language) else { return }
        viewers.add(viewer)
        hasTree = true
        worker.queue.async { [worker] in _ = worker.spans(for: text, language: language, in: NSRange(location: 0, length: 1)) }
    }

    /// The colored spans of `text` in `range`, or nil when they take too long.
    /// Then `didCatchUp` follows; until it does, what is on screen can stay.
    func spans(for text: String, language: String, in range: NSRange, viewer: AnyObject) -> [SyntaxSpan]? {
        guard MultiLanguageHighlighter.hasHighlighting(for: language) else { return [] }
        viewers.add(viewer)
        hasTree = true
        // Without a tree, an editor has just opened the file, and some colors are better than none.
        let isNew = answered.isEmpty
        let kept = remembered?.spans(for: text, language: language, in: range, needsAll: !isNew)
        // Editors ask again after a late answer. They get that one, not another late one.
        let isKnown = answered.contains(range, of: text)
        guard !isBehind, !isKnown || kept == nil else { return kept }
        let answer = MutexBox<[SyntaxSpan]>(initialState: [])
        let time = MutexBox<TimeInterval>(initialState: 0)
        let job: @Sendable () -> Void = { [worker] in
            let start = ProcessInfo.processInfo.systemUptime
            let spans = worker.show(Shown(text: text, language: language, range: range))
            time.withLock { $0 = ProcessInfo.processInfo.systemUptime - start }
            answer.withLock { $0 = spans }
        }
        // Waiting for a work item lends it the main thread's priority.
        let work = DispatchWorkItem(block: job)
        worker.queue.async(execute: work)
        let take: @MainActor (DocumentSyntax) -> [SyntaxSpan] = { syntax in
            let spans = answer.withLock { $0 }
            if !isKnown { syntax.lastTime = time.withLock { $0 } }
            syntax.answered.add(range, of: text)
            syntax.remembered = Remembered(text: text, language: language, parts: [(range, spans)])
            return spans
        }
        // Waiting is pointless with colors kept from before the tree was dropped,
        // and when the last answer took too long, unless this one is known.
        if !isNew || kept == nil, isKnown || lastTime <= longestWait, work.wait(timeout: .now() + longestWait) == .success {
            return take(self)
        }
        isBehind = true
        work.notify(queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isBehind = false
                _ = take(self)
                self.didCatchUp.send()
            }
        }
        return kept
    }

    /// The parts of the newest text whose colors the worker has ready.
    private struct Answered {
        private var text = ""
        private var parts = IndexSet()
        var isEmpty: Bool { parts.isEmpty }

        func contains(_ range: NSRange, of text: String) -> Bool {
            parts.contains(integersIn: range.location..<NSMaxRange(range)) && text.isSameText(as: self.text)
        }

        mutating func add(_ range: NSRange, of text: String) {
            if !text.isSameText(as: self.text) { self = Answered(text: text) }
            parts.insert(integersIn: range.location..<NSMaxRange(range))
        }

        init(text: String = "") { self.text = text }
    }

    /// The same without a limit, for a caller that need not show them at once.
    /// It works in small parts, so an editor that asks meanwhile goes first. Nil
    /// when the editor's text changed since.
    func spans(for text: String, language: String, in range: NSRange) async -> [SyntaxSpan]? {
        hasTree = true
        var spans: [SyntaxSpan] = []
        var start = range.location
        var edits: Int?
        repeat {
            let part = NSRange(location: start, length: min(4_000, NSMaxRange(range) - start))
            let answer = await withCheckedContinuation { continuation in
                worker.queue.async { [worker, edits] in
                    guard edits == nil || edits == worker.edits else { return continuation.resume(returning: ([SyntaxSpan]?.none, 0)) }
                    continuation.resume(returning: (worker.spans(for: text, language: language, in: part), worker.edits))
                }
            }
            guard let found = answer.0 else { return nil }
            edits = answer.1
            spans += found
            start = NSMaxRange(part)
        } while start < NSMaxRange(range)
        return spans
    }

    /// Settles colors that edits may have left wrong, without the pause.
    func settle() async {
        while await withCheckedContinuation({ continuation in
            worker.queue.async { [worker] in
                worker.startOver { _ in continuation.resume(returning: worker.needsStartOver) }
            }
        }) {
            // Another parse is under way, or an edit came in between.
            try? await Task.sleep(for: .milliseconds(5))
        }
        remembered = nil
    }

    // MARK: - Memory

    /// Call when an editor goes. Its file may be shown again right away.
    func removeViewer(_ viewer: AnyObject) {
        viewers.remove(viewer)
        DispatchQueue.main.asyncAfter(deadline: .now() + hiddenTime) { [weak self] in
            if let self, self.viewers.allObjects.isEmpty { self.freeTree() }
        }
    }

    /// Shows what owns the tree to `body`, on the queue it lives on.
    func inspectTree(_ body: @escaping @Sendable (AnyObject?) -> Void) { worker.inspect(body) }

    /// Gives the memory back and keeps the colors last shown.
    func freeTree() {
        guard hasTree else { return }
        hasTree = false
        answered = Answered()
        lastTime = 0
        worker.freeTree { [weak self] kept in
            DispatchQueue.main.async { if self?.hasTree == false { self?.remembered = kept } }
        }
    }

    private struct Shown: Sendable {
        let text: String
        let language: String
        let range: NSRange
    }

    /// Colors of the last part shown and, once the tree is dropped, of the first screen.
    private struct Remembered: Sendable {
        let text: String
        let language: String
        let parts: [(range: NSRange, spans: [SyntaxSpan])]

        /// Nil for any other text. `needsAll` when a part of `range` is not enough.
        func spans(for text: String, language: String, in range: NSRange, needsAll: Bool) -> [SyntaxSpan]? {
            guard language == self.language, let part = parts.first(where: {
                let common = NSIntersectionRange($0.range, range)
                return needsAll ? common == range : common.length > 0
            }), text.isSameText(as: self.text) else { return nil }
            return part.spans.compactMap { span in
                let clipped = NSIntersectionRange(span.range, range)
                return clipped.length > 0 ? SyntaxSpan(range: clipped, token: span.token) : nil
            }
        }
    }

    /// Everything here that changes, but `editCount`, is used on `queue` only.
    private final class Worker: @unchecked Sendable {
        let queue = DispatchQueue(label: "com.burin.code.syntax", qos: .userInitiated)
        private let fullParses: DispatchQueue
        private let pause: TimeInterval
        private var lastFullParse: TimeInterval = 0
        private var isStartingOver = false
        private var highlighter: MultiLanguageHighlighter?
        private var lastShown: Shown?
        /// Counts the texts an editor has shown and the trees dropped.
        private(set) var edits: Int {
            get { editCount.withLock { $0 } }
            set { editCount.withLock { $0 = newValue } }
        }
        /// Also read by a full parse that is about to begin.
        private let editCount = MutexBox(initialState: 0)
        var didStartOver: @Sendable () -> Void = {}

        init(fullParses: DispatchQueue, pause: TimeInterval) {
            self.fullParses = fullParses
            self.pause = pause
        }

        func spans(for text: String, language: String, in range: NSRange) -> [SyntaxSpan] {
            let highlighter = highlighter ?? MultiLanguageHighlighter()
            self.highlighter = highlighter
            return highlighter.spans(for: text, language: language, in: range)
        }

        /// Colors for an editor. Those that an edit may have left wrong are
        /// settled when no other edit follows for a moment.
        func show(_ shown: Shown) -> [SyntaxSpan] {
            if lastShown.map({ !$0.text.isSameText(as: shown.text) }) ?? true { edits += 1 }
            lastShown = shown
            let spans = spans(for: shown.text, language: shown.language, in: shown.range)
            if highlighter?.mayBeStale == true {
                startOverSoon()
            }
            return spans
        }

        private func startOverSoon() {
            queue.asyncAfter(deadline: .now() + max(pause, lastFullParse)) { [weak self, edits] in
                guard let self, edits == self.edits, !self.isStartingOver else { return }
                self.startOver { isNew in if isNew { self.didStartOver() } }
            }
        }

        var needsStartOver: Bool { lastShown != nil && highlighter?.mayBeStale == true }

        /// Parses the whole text into a new tree beside the old one, so a key
        /// pressed meanwhile does not wait for it. An edit makes it useless, and
        /// the next one begins after a new pause. Only one runs at a time.
        func startOver(_ done: @escaping @Sendable (_ isNew: Bool) -> Void) {
            guard needsStartOver, !isStartingOver, let shown = lastShown else { return done(false) }
            isStartingOver = true
            fullParses.async { [edits] in
                nonisolated(unsafe) var fresh: MultiLanguageHighlighter?
                let start = ProcessInfo.processInfo.systemUptime
                if edits == self.edits {
                    fresh = MultiLanguageHighlighter()
                    _ = fresh?.spans(for: shown.text, language: shown.language, in: shown.range)
                }
                let time = ProcessInfo.processInfo.systemUptime - start
                self.queue.async {
                    self.isStartingOver = false
                    if fresh != nil { self.lastFullParse = time }
                    let isNew = fresh != nil && edits == self.edits
                    if isNew {
                        nonisolated(unsafe) let old = self.highlighter
                        self.highlighter = fresh
                        self.fullParses.async { withExtendedLifetime(old) {} }
                    } else if self.needsStartOver {
                        self.startOverSoon()
                    }
                    done(isNew)
                }
            }
        }

        func inspect(_ body: @escaping @Sendable (AnyObject?) -> Void) {
            queue.async { body(self.highlighter) }
        }

        /// A large tree takes about 10 ms to free, so that happens here too.
        func freeTree(_ remember: (@Sendable (Remembered?) -> Void)? = nil) {
            queue.async {
                if let remember {
                    remember(self.lastShown.map { last in
                        let top = NSRange(location: 0, length: min(12_000, last.text.utf16.count))
                        return Remembered(text: last.text, language: last.language, parts: [last.range, top].map {
                            ($0, self.spans(for: last.text, language: last.language, in: $0))
                        })
                    })
                }
                self.highlighter = nil
                self.lastShown = nil
                // Stops a minimap halfway, which would build the tree again.
                self.edits += 1
            }
        }
    }
}
