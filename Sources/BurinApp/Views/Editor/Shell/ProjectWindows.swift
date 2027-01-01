import AppKit
import SwiftUI

/// The open project windows, and which of them the user is working in.
///
/// Menu commands and shortcuts are sent to the whole app. Only the window in
/// front may act on one, so a view takes them through `onWindowCommand`.
@MainActor
final class ProjectWindows: ObservableObject {
    static let shared = ProjectWindows()

    private struct Entry {
        weak var window: NSWindow?
        weak var services: EditorServices?
    }
    /// The one in front is last. Settings or a panel can have the keyboard
    /// without changing that.
    private var entries: [Entry] = [] {
        didSet { if isEmpty != entries.isEmpty { isEmpty = entries.isEmpty } }
    }
    /// True when no project window is open, only Settings or another window.
    @Published private(set) var isEmpty = true
    /// A command that opened a window, for that window to run.
    private var waiting: (() -> Void)?

    var open: [EditorServices] { entries.compactMap { $0.window == nil ? nil : $0.services } }

    /// A window in the Dock takes a command only when all of them are there.
    var front: NSWindow? {
        let windows = entries.compactMap(\.window)
        return windows.last { !$0.isMiniaturized } ?? windows.last
    }

    func add(_ window: NSWindow, _ services: EditorServices) {
        guard !entries.contains(where: { $0.window === window }) else { return }
        // A window opened behind the others does not take their commands.
        entries.insert(Entry(window: window, services: services), at: window.isKeyWindow ? entries.count : 0)
    }

    func bringToFront(_ window: NSWindow) {
        guard let index = entries.firstIndex(where: { $0.window === window }) else { return }
        entries.append(entries.remove(at: index))
    }

    func remove(_ window: NSWindow) {
        entries.removeAll { $0.window == nil || $0.window === window }
    }

    // MARK: - Commands

    /// These make sense without a project window: they open one.
    static func opensWindow(_ name: Notification.Name) -> Bool {
        [.openFolder, .openRecentProject, .newProject].contains(name)
    }

    /// Whether anything would happen. Menu items that would do nothing are dim.
    func canTake(_ name: Notification.Name) -> Bool {
        !isEmpty || Self.opensWindow(name) || name == .cycleTranscriptDensity
    }

    /// Sends a command to the front project window, which comes forward if it
    /// was in the Dock.
    func send(_ name: Notification.Name, userInfo: [String: Any]? = nil, openWindow: () -> Void = {}) {
        guard canTake(name) else { return NSSound.beep() }
        let post = { NotificationCenter.default.post(name: name, object: nil, userInfo: userInfo) }
        guard !isEmpty || !Self.opensWindow(name) else {
            waiting = post
            return openWindow()
        }
        if let front, front.isMiniaturized { front.makeKeyAndOrderFront(nil) }
        post()
    }

    /// A new window is ready for the command that opened it.
    func runWaitingCommand() {
        guard let command = waiting else { return }
        waiting = nil
        DispatchQueue.main.async(execute: command)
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
            guard services?.isInFront != false else { return }
            #if DEBUG
            if let intercept = WindowCommands.intercept { return intercept(name, services) }
            #endif
            perform(notification)
        }
    }
}

#if DEBUG
/// Lets a test see who takes a command without running it.
@MainActor
enum WindowCommands {
    static var intercept: ((Notification.Name, EditorServices?) -> Void)?
}
#endif

extension View {
    /// Handles something the user asked for, in the front project window only.
    /// For news that every window should hear, use `onReceive`.
    func onWindowCommand(_ name: Notification.Name, perform: @escaping (Notification) -> Void) -> some View {
        modifier(WindowCommandModifier(name: name, perform: perform))
    }
}

/// Takes a project window's content away when the window closes. macOS keeps
/// some closed windows, and with them every service and file watcher inside.
struct ProjectWindowContent<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @State private var isClosed = false

    var body: some View {
        ZStack { if !isClosed { content() } }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(WindowCloseObserver(isClosed: $isClosed))
    }
}

private struct WindowCloseObserver: NSViewRepresentable {
    @Binding var isClosed: Bool

    func makeNSView(context: Context) -> ObserverView { ObserverView() }
    func updateNSView(_ view: ObserverView, context: Context) { view.setClosed = { isClosed = $0 } }

    final class ObserverView: NSView {
        var setClosed: (Bool) -> Void = { _ in }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard let newWindow else { return }
            center.addObserver(self, selector: #selector(willClose), name: NSWindow.willCloseNotification, object: newWindow)
            center.addObserver(self, selector: #selector(didShow), name: NSWindow.didBecomeKeyNotification, object: newWindow)
        }

        @objc private func willClose() {
            setClosed(true)
            // A window that is off screen may never draw again by itself.
            let content = window?.contentView
            DispatchQueue.main.async { content?.layoutSubtreeIfNeeded() }
        }

        @objc private func didShow() { setClosed(false) }
    }
}
