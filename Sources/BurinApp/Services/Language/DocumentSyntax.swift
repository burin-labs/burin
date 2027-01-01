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
    var longestWait: TimeInterval
    private let viewers = NSHashTable<AnyObject>.weakObjects()
    private let worker = Worker()

    nonisolated init(longestWait: TimeInterval = DocumentSyntax.longestWait) {
        self.longestWait = longestWait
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
        let job: @Sendable () -> Void = { [worker] in
            let spans = worker.spans(for: text, language: language, in: range)
            worker.lastShown = Shown(text: text, language: language, range: range)
            answer.withLock { $0 = spans }
        }
        // Waiting for a work item lends it the main thread's priority.
        let work = DispatchWorkItem(block: job)
        worker.queue.async(execute: work)
        // Colors kept from before the tree was dropped save waiting for a new one.
        let kept = remembered?.spans(for: text, language: language, in: range)
        if kept == nil, work.wait(timeout: .now() + longestWait) == .success {
            remembered = nil
            return answer.withLock { $0 }
        }
        isBehind = true
        work.notify(queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                self?.isBehind = false
                self?.remembered = nil
                self?.didCatchUp.send()
            }
        }
        return kept
    }

    /// The same without a limit, for a caller that need not show them at once.
    func spans(for text: String, language: String, in range: NSRange) async -> [SyntaxSpan] {
        noteUse(of: text)
        return await withCheckedContinuation { continuation in
            worker.queue.async { [worker] in
                continuation.resume(returning: worker.spans(for: text, language: language, in: range))
            }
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
        worker.freeTree { [weak self] kept in
            DispatchQueue.main.async { if self?.hasTree == false { self?.remembered = kept } }
        }
    }

    private struct Shown {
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

    /// Everything here but `queue` is used on `queue` only.
    private final class Worker: @unchecked Sendable {
        let queue = DispatchQueue(label: "com.burin.code.syntax", qos: .userInitiated)
        private var highlighter: MultiLanguageHighlighter?
        var lastShown: Shown?

        func spans(for text: String, language: String, in range: NSRange) -> [SyntaxSpan] {
            let highlighter = highlighter ?? MultiLanguageHighlighter()
            self.highlighter = highlighter
            return highlighter.spans(for: text, language: language, in: range)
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
