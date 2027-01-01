import AppKit

/// Frees a closed editor's text and layout once its view is gone. For a large
/// file that takes several milliseconds, which would hold up drawing the next
/// one, so it waits for a moment without input and does one thing at a time. It
/// stays on the main thread: TextKit does not say who else may still hold them.
@MainActor
final class LateRelease {
    private static var waiting: [NSTextStorage] = []
    private static var isScheduled = false
    private nonisolated(unsafe) let storage: NSTextStorage

    init(_ storage: NSTextStorage) { self.storage = storage }

    deinit {
        nonisolated(unsafe) let storage = storage
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                Self.waiting.append(storage)
                Self.schedule()
                SyntaxTreeMemory.shared.trimSoon()
            }
        }
    }

    private static func schedule() {
        guard !isScheduled, !waiting.isEmpty else { return }
        isScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            isScheduled = false
            // Quick switching must not pile them up.
            if waiting.count > 2 { waiting.removeFirst(waiting.count - 2) }
            if !EditorInput.isRecent { releaseOne() }
            schedule()
        }
    }

    private static func releaseOne() {
        guard let storage = waiting.first else { return }
        if let layoutManager = storage.layoutManagers.first {
            storage.removeLayoutManager(layoutManager)
        } else {
            waiting.removeFirst()
        }
    }
}

@MainActor
enum EditorInput {
    /// Whether someone typed, scrolled or moved the mouse here a moment ago.
    static var isRecent: Bool {
        guard let event = NSApp.currentEvent else { return false }
        return ProcessInfo.processInfo.systemUptime - event.timestamp < 0.3
    }
}
