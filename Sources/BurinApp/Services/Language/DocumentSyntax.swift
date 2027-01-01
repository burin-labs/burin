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
/// The document owns this, so showing its file again parses nothing. When a
/// hidden file's tree had to go, its last colors are shown while it is parsed.
@MainActor
final class DocumentSyntax {
    /// The longest the main thread waits for colors: half a frame at 60 Hz.
    nonisolated static let longestWait: TimeInterval = 0.008

    /// Sent when colors that took too long are ready. Ask again: the text or
    /// the part on screen may have changed, and a late answer is never used.
    let didCatchUp = PassthroughSubject<Void, Never>()

    fileprivate private(set) var lastUse: TimeInterval = 0
    private var length = 0
    private var isBehind = false
    private var hasTree = false
    private var remembered: Remembered?
    private var answered = Answered()
    /// How long the worker took for the last colors that were new.
    private var lastTime: TimeInterval = 0
    var longestWait: TimeInterval
    private let viewers = NSHashTable<AnyObject>.weakObjects()
    private let worker: Worker

    /// `pause` is how long nobody types before the whole text is parsed again.
    nonisolated init(
        longestWait: TimeInterval = DocumentSyntax.longestWait, pause: TimeInterval = 0.5,
        fullParses: DispatchQueue = DispatchQueue(label: "com.burin.code.syntax.full", qos: .utility)
    ) {
        self.longestWait = longestWait
        worker = Worker(fullParses: fullParses, pause: pause)
        worker.didStartOver = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.didCatchUp.send() } }
        }
    }

    deinit { worker.freeTree() }

    /// Starts on a file that is about to be shown.
    func prepare(_ text: String, language: String) {
        guard MultiLanguageHighlighter.hasHighlighting(for: language) else { return }
        noteUse(of: text)
        worker.queue.async { [worker] in _ = worker.spans(for: text, language: language, in: NSRange(location: 0, length: 1)) }
    }

    /// The colored spans of `text` in `range`, or nil when they take too long.
    /// Then `didCatchUp` follows; until it does, what is on screen can stay.
    func spans(for text: String, language: String, in range: NSRange, viewer: AnyObject) -> [SyntaxSpan]? {
        guard MultiLanguageHighlighter.hasHighlighting(for: language) else { return [] }
        viewers.add(viewer)
        noteUse(of: text)
        guard !isBehind else { return remembered?.spans(for: text, language: language, in: range) }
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
        // Waiting is pointless with colors kept from before the tree was dropped,
        // and when the last answer took too long, unless this one is known.
        let kept = remembered?.spans(for: text, language: language, in: range)
        let isKnown = answered.contains(range, of: text)
        if kept == nil, isKnown || lastTime <= longestWait, work.wait(timeout: .now() + longestWait) == .success {
            if !isKnown { lastTime = time.withLock { $0 } }
            remembered = nil
            answered.add(range, of: text)
            return answer.withLock { $0 }
        }
        isBehind = true
        work.notify(queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isBehind = false
                self.remembered = nil
                if !isKnown { self.lastTime = time.withLock { $0 } }
                self.answered.add(range, of: text)
                self.didCatchUp.send()
            }
        }
        return kept
    }

    /// The parts of the newest text whose colors the worker has ready.
    private struct Answered {
        private var text = ""
        private var parts = IndexSet()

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
        noteUse(of: text)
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
    }

    // MARK: - Memory

    private func noteUse(of text: String) {
        length = text.utf16.count
        hasTree = true
        lastUse = ProcessInfo.processInfo.systemUptime
        SyntaxTreeMemory.shared.add(self)
    }

    /// Whether some pane shows the file.
    fileprivate var isOnScreen: Bool { !viewers.allObjects.isEmpty }

    /// Measured on C and Swift files of 1,000 to 50,000 lines: a tree takes 31
    /// to 58 bytes for each character.
    fileprivate var bytes: Int { hasTree ? length * 55 : 0 }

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

    /// Colors of the first screen and of the last part shown.
    private struct Remembered: Sendable {
        let text: String
        let language: String
        let parts: [(range: NSRange, spans: [SyntaxSpan])]

        func spans(for text: String, language: String, in range: NSRange) -> [SyntaxSpan]? {
            guard language == self.language, let part = parts.first(where: { NSIntersectionRange($0.range, range).length > 0 }),
                  text.isSameText(as: self.text) else { return nil }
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

/// Limits what the trees of open files that no pane shows may take. The ones
/// used last stay.
@MainActor
final class SyntaxTreeMemory {
    static let shared = SyntaxTreeMemory(limit: 64 << 20)

    var limit: Int
    private let used = NSHashTable<DocumentSyntax>.weakObjects()
    private var isTrimScheduled = false
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)

    init(limit: Int) {
        self.limit = limit
        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.trim(to: 0) }
        }
        pressure.activate()
    }

    func add(_ syntax: DocumentSyntax) { used.add(syntax) }

    /// Call when an editor's view goes. A moment later the rest of it has too.
    func trimSoon() {
        guard !isTrimScheduled else { return }
        isTrimScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.isTrimScheduled = false
            self.trim(to: self.limit)
        }
    }

    func trim(to limit: Int) {
        var total = 0
        for hidden in used.allObjects.filter({ !$0.isOnScreen }).sorted(by: { $0.lastUse > $1.lastUse }) {
            guard total + hidden.bytes > limit else {
                total += hidden.bytes
                continue
            }
            hidden.freeTree()
        }
    }
}
