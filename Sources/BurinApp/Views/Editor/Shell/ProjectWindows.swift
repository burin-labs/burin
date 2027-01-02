import AppKit
import SwiftUI

/// The open project windows, and which of them the user is working in.
///
/// Menu commands and shortcuts are sent to the whole app. Only the window in
/// front may act on one, so a view takes them through `onWindowCommand`.
/// What a project does by itself, such as showing the file its assistant
/// edits, names its window instead: see `EditorServices.takes(_:)`.
@MainActor
final class ProjectWindows: ObservableObject {
    static let shared = ProjectWindows()
    static let sceneID = "burin.project"

    private struct Entry {
        weak var window: NSWindow?
        weak var services: EditorServices?
    }
    /// The one in front is last. Settings or a panel can have the keyboard
    /// without changing that. A closed window is not here, though macOS can
    /// keep it, and everything in it, for a while.
    private var entries: [Entry] = [] { didSet { updateCommands() } }

    /// What the window in front can do now, for the menus and the palette.
    /// Published only when that changes, because the whole menu bar is redrawn.
    @Published private(set) var commands: Set<Notification.Name> = []
    private var isUpdatingCommands = false

    var open: [EditorServices] { entries.compactMap { $0.window == nil ? nil : $0.services } }

    /// A window in the Dock takes a command only when all of them are there.
    var front: NSWindow? {
        let windows = entries.compactMap(\.window)
        return windows.last { !$0.isMiniaturized } ?? windows.last
    }

    var frontServices: EditorServices? {
        guard let front else { return nil }
        return entries.last { $0.window === front }?.services
    }

    /// The folder of the project in front; nil without a project window.
    var frontProjectRoot: String? {
        guard let root = frontServices?.conversation.projectRoot, !root.isEmpty else { return nil }
        return root
    }

    /// Waits for the views that come and go together, as when a file opens.
    func updateCommands() {
        guard !isUpdatingCommands else { return }
        isUpdatingCommands = true
        DispatchQueue.main.async { [self] in
            isUpdatingCommands = false
            let now = Set((frontServices?.commandViews ?? [:]).keys)
            if now != commands { commands = now }
        }
    }

    /// Until the first window is there, which macOS makes.
    var isStarting = true

    /// Set by the first window.
    var openWindow: OpenWindowAction?

    /// Makes a window with the start page. It asks for its request itself.
    var openNew: () -> Void = { ProjectWindows.shared.openWindow?(id: ProjectWindows.sceneID) }

    /// The window a request is for: the one with its project, for a file also
    /// one with a folder around it, or else one without a project. A request
    /// without a project is for the window in front.
    func window(for request: SystemIntegrationAction) -> EditorServices? {
        guard let project = request.projectPath else {
            return entries.last { $0.window != nil && $0.window === front }?.services
        }
        if let owner = open.last(where: { $0.projectPath == project }) { return owner }
        if case .openFile(let path, _) = request {
            let file = (path as NSString).standardizingPath
            let around = open.filter { window in window.projectPath.map { file.hasPrefix($0 + "/") } ?? false }
            if let nearest = around.max(by: { ($0.projectPath ?? "").count < ($1.projectPath ?? "").count }) { return nearest }
        }
        return open.last { $0.projectPath == nil }
    }

    /// Shows what was asked for. A window still being made is not there yet.
    func show(_ services: EditorServices) {
        if let window = services.window { bringToFront(window) }
        DispatchQueue.main.async { [weak services] in services?.window?.makeKeyAndOrderFront(nil) }
    }

    func add(_ window: NSWindow, _ services: EditorServices) {
        isStarting = false
        // A window opened behind the one in use does not take its commands.
        let isBehind = NSApp.keyWindow.map { $0 !== window && $0.isProjectWindow } ?? false
        remove(window)
        entries.insert(Entry(window: window, services: services), at: isBehind ? 0 : entries.count)
    }

    func bringToFront(_ window: NSWindow) {
        guard let index = entries.firstIndex(where: { $0.window === window }) else { return }
        entries.append(entries.remove(at: index))
    }

    func remove(_ window: NSWindow) {
        entries.removeAll { $0.window == nil || $0.window === window }
    }

    /// Closes every window once the person has answered for all of them. The
    /// system's own command closes them one by one and presses no close button,
    /// which is what asks.
    func closeAll() {
        let others = NSApp.windows.filter { $0.styleMask.contains(.closable) && ($0.isVisible || $0.isMiniaturized) }
        let windows = Set(entries.compactMap(\.window) + others)
        guard windows.allSatisfy({ $0.attachedSheet == nil }) else { return NSSound.beep() }
        guard UnsavedChangesManager.shared.promptForUnsavedChanges() == .terminateNow else { return }
        open.forEach { $0.didAnswerForEdits = true }
        windows.forEach { $0.close() }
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
    let isAvailable: Bool
    let perform: (Notification) -> Void
    @Environment(\.projectWindowServices) private var services
    @State private var isCounted = false

    func body(content: Content) -> some View {
        content.onReceive(NotificationCenter.default.publisher(for: name)) { notification in
            if services?.takes(notification) != false { perform(notification) }
        }
        .onAppear { count(isAvailable) }
        .onChange(of: isAvailable) { count(isAvailable) }
        .onDisappear { count(false) }
    }

    private func count(_ takes: Bool) {
        guard takes != isCounted, let services else { return }
        isCounted = takes
        services.countView(taking: name, by: takes ? 1 : -1)
    }
}

extension View {
    /// Handles something the user asked for, in the front project window or in
    /// the one the sender names.
    /// For news that every window should hear, use `onReceive`.
    /// While no view takes a command, or `when` is false, it is dim in the
    /// menus, its key does nothing and the palette leaves it out.
    func onWindowCommand(
        _ name: Notification.Name, when isAvailable: Bool = true, perform: @escaping (Notification) -> Void
    ) -> some View {
        modifier(WindowCommandModifier(name: name, isAvailable: isAvailable, perform: perform))
    }
}
