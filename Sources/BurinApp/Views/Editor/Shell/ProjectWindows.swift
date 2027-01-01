import AppKit
import SwiftUI

/// The open project windows, and which of them the user is working in.
///
/// Menu commands and shortcuts are sent to the whole app. Only the window in
/// front may act on one, so a view takes them through `onWindowCommand`.
@MainActor
final class ProjectWindows {
    static let shared = ProjectWindows()

    private struct Entry { weak var window: NSWindow? }
    /// The one in front is last. Settings or a panel can have the keyboard
    /// without changing that. A closed window is not here, though macOS can
    /// keep it, and everything in it, for a while.
    private var entries: [Entry] = []

    /// A window in the Dock takes a command only when all of them are there.
    var front: NSWindow? {
        let windows = entries.compactMap(\.window)
        return windows.last { !$0.isMiniaturized } ?? windows.last
    }

    func add(_ window: NSWindow) {
        // A window opened behind the one in use does not take its commands.
        let isBehind = NSApp.keyWindow.map { $0 !== window && $0.isProjectWindow } ?? false
        remove(window)
        entries.insert(Entry(window: window), at: isBehind ? 0 : entries.count)
    }

    func bringToFront(_ window: NSWindow) {
        remove(window)
        entries.append(Entry(window: window))
    }

    func remove(_ window: NSWindow) {
        entries.removeAll { $0.window == nil || $0.window === window }
    }
}

private struct ProjectWindowServicesKey: EnvironmentKey {
    static let defaultValue: EditorServices? = nil
}

extension EnvironmentValues {
    /// The services of the project window a view is in; nil outside one.
    var projectWindowServices: EditorServices? {
        get { self[ProjectWindowServicesKey.self] }
        set { self[ProjectWindowServicesKey.self] = newValue }
    }
}

private struct WindowCommandModifier: ViewModifier {
    let name: Notification.Name
    let perform: (Notification) -> Void
    @Environment(\.projectWindowServices) private var services

    func body(content: Content) -> some View {
        content.onReceive(NotificationCenter.default.publisher(for: name)) { notification in
            if services?.isInFront != false { perform(notification) }
        }
    }
}

extension View {
    /// Handles something the user asked for, in the front project window only.
    /// For news that every window should hear, use `onReceive`.
    func onWindowCommand(_ name: Notification.Name, perform: @escaping (Notification) -> Void) -> some View {
        modifier(WindowCommandModifier(name: name, perform: perform))
    }
}
