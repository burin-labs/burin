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
/// The document owns this, so showing its file again parses nothing.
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
        worker.queue.async { [worker] in _ = worker.spans(for: text, language: language, in: NSRange(location: 0, length: 1)) }
    }

    /// The colored spans of `text` in `range`, or nil when they take too long.
    /// Then `didCatchUp` follows; until it does, what is on screen can stay.
    func spans(for text: String, language: String, in range: NSRange, viewer: AnyObject) -> [SyntaxSpan]? {
        guard MultiLanguageHighlighter.hasHighlighting(for: language) else { return [] }
        viewers.add(viewer)
        noteUse(of: text)
        guard !isBehind else { return nil }
        let answer = MutexBox<[SyntaxSpan]>(initialState: [])
        let job: @Sendable () -> Void = { [worker] in
            let spans = worker.spans(for: text, language: language, in: range)
            answer.withLock { $0 = spans }
        }
        // Waiting for a work item lends it the main thread's priority.
        let work = DispatchWorkItem(block: job)
        worker.queue.async(execute: work)
        if work.wait(timeout: .now() + longestWait) == .success { return answer.withLock { $0 } }
        isBehind = true
        work.notify(queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                self?.isBehind = false
                self?.didCatchUp.send()
            }
        }
        return nil
    }

    /// The same without a limit, for a caller that need not show them at once.
    func spans(for text: String, language: String, in range: NSRange) async -> [SyntaxSpan] {
        await withCheckedContinuation { continuation in
            worker.queue.async { [worker] in
                continuation.resume(returning: worker.spans(for: text, language: language, in: range))
            }
        }
    }

    // MARK: - Memory

    private func noteUse(of text: String) {
        length = text.utf16.count
        lastUse = ProcessInfo.processInfo.systemUptime
        SyntaxTreeMemory.shared.didUse(self)
    }

    /// Whether some pane shows the file.
    fileprivate var isOnScreen: Bool { !viewers.allObjects.isEmpty }

    /// Measured on C and Swift files of 1,000 to 50,000 lines: a tree takes 40
    /// to 58 bytes for each character.
    fileprivate var bytes: Int { length * 55 }

    /// Shows what owns the tree to `body`, on the queue it lives on.
    func inspectTree(_ body: @escaping @Sendable (AnyObject?) -> Void) { worker.inspect(body) }

    fileprivate func freeTree() {
        length = 0
        worker.freeTree()
    }

    /// Everything here but `queue` is used on `queue` only.
    private final class Worker: @unchecked Sendable {
        let queue = DispatchQueue(label: "com.burin.code.syntax", qos: .userInitiated)
        private var highlighter: MultiLanguageHighlighter?

        func spans(for text: String, language: String, in range: NSRange) -> [SyntaxSpan] {
            let highlighter = highlighter ?? MultiLanguageHighlighter()
            self.highlighter = highlighter
            return highlighter.spans(for: text, language: language, in: range)
        }

        func inspect(_ body: @escaping @Sendable (AnyObject?) -> Void) {
            queue.async { body(self.highlighter) }
        }

        /// A large tree takes about 10 ms to free, so that happens here too.
        func freeTree() {
            queue.async { self.highlighter = nil }
        }
    }
}

/// Limits what the trees of open files that no pane shows may take. The ones
/// used last stay; a file whose tree is gone is parsed again when it is shown.
@MainActor
final class SyntaxTreeMemory {
    static let shared = SyntaxTreeMemory(limit: 256 << 20)

    private let limit: Int
    private let used = NSHashTable<DocumentSyntax>.weakObjects()
    private weak var latest: DocumentSyntax?

    init(limit: Int) { self.limit = limit }

    func didUse(_ syntax: DocumentSyntax) {
        guard latest !== syntax else { return }
        latest = syntax
        used.add(syntax)
        var total = 0
        for hidden in used.allObjects.filter({ !$0.isOnScreen }).sorted(by: { $0.lastUse > $1.lastUse }) {
            total += hidden.bytes
            guard total > limit else { continue }
            hidden.freeTree()
            used.remove(hidden)
        }
    }
}
