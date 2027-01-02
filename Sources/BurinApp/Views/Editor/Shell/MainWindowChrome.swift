import AppKit
import Combine
import SwiftUI

/// The main window's title, shown in the Window menu and Mission Control.
enum MainWindowTitle {
    static func text(projectName: String?, filePath: String?) -> String {
        let parts = [projectName, filePath.map { ($0 as NSString).lastPathComponent }]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? "Burin Code" : parts.joined(separator: " \u{2014} ")
    }
}

/// Room the window's buttons take from the leftmost pane header.
@MainActor
final class WindowButtonSpace: ObservableObject {
    /// Clears the zoom button and the gap macOS leaves after it.
    static let width: CGFloat = 80

    /// Zero in full screen, where macOS hides the buttons.
    @Published fileprivate(set) var leading = width
}

extension NSWindow {
    /// True for a window that holds a project, not Settings or a panel.
    var isProjectWindow: Bool { toolbar?.identifier == MainWindowChrome.toolbarIdentifier }

    /// True while the person works in a different project window. Its editors
    /// can still move, when that window edits a file both show.
    var isBehindAnotherProject: Bool {
        isProjectWindow && ProjectWindows.shared.front.map { $0 !== self } ?? false
    }
}

/// Merges the pane headers into the system title bar.
///
/// An empty unified compact toolbar makes the title bar one header tall and
/// centers the window's buttons in it. The headers draw there themselves,
/// except in agent mode, which keeps a plain title bar with its title.
///
/// It also sets the window's title. `navigationTitle` must not be used here:
/// SwiftUI shows the title again, over the headers, each time that changes.
struct MainWindowChrome: NSViewRepresentable {
    static let toolbarIdentifier = NSToolbar.Identifier("burin.mainWindow")

    let title: String
    let representedPath: String?
    let backgroundColor: Color
    let headersFillTitleBar: Bool
    let documents: OpenDocuments
    let buttonSpace: WindowButtonSpace
    let conversation: ConversationManager
    var didMove: (NSWindow?) -> Void = { _ in }
    var mayClose: () -> Bool = { true }
    var willClose: () -> Void = {}

    func makeNSView(context: Context) -> BindingView { BindingView() }

    func updateNSView(_ view: BindingView, context: Context) {
        // An unsaved draft has no file to point at.
        view.representedURL = representedPath.flatMap { path in
            FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil
        }
        view.title = title
        view.color = NSColor(backgroundColor)
        view.headersFillTitleBar = headersFillTitleBar
        view.buttonSpace = buttonSpace
        view.conversation = conversation
        view.didMove = didMove
        view.mayClose = mayClose
        view.willClose = willClose
        if let window = view.window {
            conversation.isInWindow = true
            didMove(window)
        }
        view.apply()
        view.follow(documents)
    }

    final class BindingView: NSView {
        var title = ""
        var representedURL: URL?
        var color: NSColor?
        var headersFillTitleBar = true
        weak var buttonSpace: WindowButtonSpace?
        weak var conversation: ConversationManager?
        var didMove: (NSWindow?) -> Void = { _ in }
        var mayClose: () -> Bool = { true }
        var willClose: () -> Void = {}
        private var systemClose: (target: AnyObject?, action: Selector?)?
        private var documents: OpenDocuments?
        private var openings: AnyCancellable?
        private var edits: AnyCancellable?
        private var windowEvents: Set<AnyCancellable> = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            documents?.isInWindow = window != nil
            conversation?.isInWindow = window != nil
            didMove(window)
            apply()
            showEdited()
            observeWindow()
        }

        func apply() {
            guard let window, let color else { return }
            if !window.isProjectWindow {
                window.styleMask.insert(.fullSizeContentView)
                let toolbar = NSToolbar(identifier: MainWindowChrome.toolbarIdentifier)
                toolbar.allowsUserCustomization = false
                window.toolbar = toolbar
                window.toolbarStyle = .unifiedCompact
                window.titlebarSeparatorStyle = .none
                toolbar.isVisible = !window.styleMask.contains(.fullScreen)
            }
            askBeforeClosing(window)
            if window.title != title { window.title = title }
            window.titleVisibility = headersFillTitleBar ? .hidden : .visible
            window.representedURL = representedURL
            window.titlebarAppearsTransparent = true
            window.backgroundColor = color
        }

        /// SwiftUI owns the window's delegate, so the close button asks instead.
        private func askBeforeClosing(_ window: NSWindow) {
            guard let button = window.standardWindowButton(.closeButton), button.target !== self else { return }
            systemClose = (button.target, button.action)
            button.target = self
            button.action = #selector(closeWindow)
        }

        @objc private func closeWindow(_ sender: NSButton) {
            // The system would close the other windows too, unasked.
            if NSApp.currentEvent?.modifierFlags.contains(.option) == true { return ProjectWindows.shared.closeAll() }
            guard mayClose(), let action = systemClose?.action else { return }
            NSApp.sendAction(action, to: systemClose?.target ?? window, from: sender)
        }

        /// The close button shows a dot while any open file has unsaved edits.
        func follow(_ documents: OpenDocuments) {
            guard documents !== self.documents else { return }
            self.documents = documents
            if window != nil { documents.isInWindow = true }
            openings = documents.changes.sink { [weak self] in self?.followEdits() }
            followEdits()
        }

        private func followEdits() {
            edits = Publishers.MergeMany((documents?.all.values).map(Array.init)?.map(\.objectWillChange) ?? [])
                .debounce(for: .milliseconds(100), scheduler: DispatchQueue.main)
                .sink { [weak self] _ in self?.showEdited() }
            showEdited()
        }

        private func showEdited() {
            window?.isDocumentEdited = documents?.all.values.contains(where: \.hasUnsavedChanges) ?? false
        }

        private func observeWindow() {
            windowEvents = []
            guard let window else { return }
            func on(_ name: Notification.Name, _ action: @escaping (BindingView, NSWindow) -> Void) {
                // Naming the window as the publisher's object would keep it, and
                // everything in it, alive after it closes.
                NotificationCenter.default.publisher(for: name)
                    .sink { [weak self, weak window] event in
                        guard let self, let window, event.object as? NSWindow === window else { return }
                        action(self, window)
                    }
                    .store(in: &windowEvents)
            }
            // An empty toolbar would cover the headers in full screen.
            on(NSWindow.willEnterFullScreenNotification) { view, window in
                window.toolbar?.isVisible = false
                view.buttonSpace?.leading = 0
            }
            on(NSWindow.willExitFullScreenNotification) { view, window in
                window.toolbar?.isVisible = true
                view.buttonSpace?.leading = WindowButtonSpace.width
            }
            on(NSWindow.willCloseNotification) { view, _ in view.willClose() }
            on(NSWindow.didBecomeKeyNotification) { view, window in
                ProjectWindows.shared.bringToFront(window)
                guard let conversation = view.conversation else { return }
                SettingsWindow.shared.follow(conversation, in: window)
            }
            // After this view update, which must not publish.
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window else { return }
                if window.styleMask.contains(.fullScreen) { buttonSpace?.leading = 0 }
                if let conversation { SettingsWindow.shared.follow(conversation, in: window, onlyIfNone: true) }
            }
        }
    }
}
