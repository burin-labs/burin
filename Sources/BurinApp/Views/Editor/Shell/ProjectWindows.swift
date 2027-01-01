import AppKit

/// The open project windows.
@MainActor
final class ProjectWindows {
    static let shared = ProjectWindows()

    private struct Entry {
        weak var window: NSWindow?
        weak var services: EditorServices?
    }
    private var entries: [Entry] = []

    var open: [EditorServices] { entries.compactMap { $0.window == nil ? nil : $0.services } }

    func add(_ window: NSWindow, _ services: EditorServices) {
        guard !entries.contains(where: { $0.window === window }) else { return }
        entries.append(Entry(window: window, services: services))
    }

    func remove(_ window: NSWindow) {
        entries.removeAll { $0.window == nil || $0.window === window }
    }
}
