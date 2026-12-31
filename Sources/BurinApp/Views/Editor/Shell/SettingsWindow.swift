import AppKit
import BurinCore
import Combine
import SwiftUI

extension Notification.Name {
    /// Settings closed, so a provider key may have been added.
    static let settingsDidClose = Notification.Name("burin.settingsDidClose")
}

/// The app's one Settings window. `.openSettings` opens it, with a
/// `SettingsDestination` as its object to land on a particular row.
@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    static let shared = SettingsWindow()

    private(set) var window: NSWindow?
    /// Some settings belong to a project: the one last in front.
    private(set) weak var conversation: ConversationManager?
    private weak var projectWindow: NSWindow?
    private(set) var destination = SettingsDestination.defaultSettings
    private var events: Set<AnyCancellable> = []

    override private init() {
        super.init()
        NotificationCenter.default.publisher(for: .openSettings)
            .sink { [weak self] in self?.open($0.object as? SettingsDestination) }
            .store(in: &events)
        // The context workbench and the trust records show in the project window.
        NotificationCenter.default.publisher(for: .openAgentContextWorkbench)
            .merge(with: NotificationCenter.default.publisher(for: .openTrustRecords))
            .sink { [weak self] _ in
                guard let self, window?.isKeyWindow == true else { return }
                projectWindow?.makeKeyAndOrderFront(nil)
            }
            .store(in: &events)
        ThemeManager.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyTheme() }
            .store(in: &events)
    }

    /// Shows the settings of the project window that came to the front.
    func follow(_ conversation: ConversationManager, in window: NSWindow, onlyIfNone: Bool = false) {
        if onlyIfNone, self.conversation != nil { return }
        projectWindow = window
        guard conversation !== self.conversation else { return }
        self.conversation = conversation
        if self.window != nil { showContent() }
    }

    /// Without a destination, an open window comes forward as it is.
    func open(_ destination: SettingsDestination? = nil) {
        guard let projectWindow, projectWindow.isVisible || projectWindow.isMiniaturized else { return }
        prepare(destination)?.makeKeyAndOrderFront(nil)
    }

    /// The window, ready to show; nil before any project window exists.
    func prepare(_ destination: SettingsDestination?) -> NSWindow? {
        guard conversation != nil else { return nil }
        if window == nil || destination != nil {
            window = window ?? makeWindow()
            applyTheme()
            self.destination = destination ?? .defaultSettings
            showContent()
        }
        return window
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        NotificationCenter.default.post(name: .settingsDidClose, object: nil)
    }

    private func showContent() {
        guard let window, let conversation else { return }
        let content = SettingsView(
            themeManager: .shared,
            secrets: .shared,
            modelRegistry: .shared,
            conversation: conversation,
            destination: destination
        )
        .toggleStyle(.burinCheckbox)
        let isNew = window.contentViewController == nil
        let frame = window.frame
        window.contentViewController = NSHostingController(rootView: content)
        if isNew {
            // Taking the content shrank the window to its smallest size.
            window.setContentSize(Self.openingSize)
            window.center()
            window.setFrameUsingName(Self.frameName)
            window.setFrameAutosaveName(Self.frameName)
        } else {
            window.setFrame(frame, display: true)
        }
    }

    static let frameName = "burin.settings"
    static let openingSize = CGSize(width: 900, height: 640)

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: Self.openingSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: true
        )
        window.title = CommandLabel.name(.openSettings) ?? "Settings"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior = [.fullScreenNone, .moveToActiveSpace]
        window.titlebarAppearsTransparent = true
        window.delegate = self
        return window
    }

    private func applyTheme() {
        let theme = ThemeManager.shared
        window?.backgroundColor = NSColor(theme.colors.panelBackground)
        window?.appearance = switch theme.colorScheme {
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        case .system: nil
        }
    }
}
