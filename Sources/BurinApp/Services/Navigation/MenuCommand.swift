import AppKit
import BurinCore
import SwiftUI

/// Debugger commands, shared by the Debug menu, the shortcuts and the editor.
enum DebugCommand {
    case resume, pause, stepOver, stepIn, stepOut, stop

    @MainActor
    func isAvailable(in debugger: DebugManager) -> Bool {
        switch self {
        case .resume, .stepOver, .stepIn, .stepOut: debugger.canInspectSelectedThread
        case .pause: debugger.isDebugging && !debugger.canInspectSelectedThread
        case .stop: debugger.isDebugging
        }
    }

    @MainActor
    func perform(in debugger: DebugManager = .shared) {
        guard isAvailable(in: debugger) else { return }
        Task {
            switch self {
            case .resume: await debugger.continueExecution()
            case .pause: await debugger.pause()
            case .stepOver: await debugger.stepOver()
            case .stepIn: await debugger.stepIn()
            case .stepOut: await debugger.stepOut()
            case .stop: await debugger.stopSession()
            }
        }
    }
}

extension KeybindingAction {
    /// Where a command goes, whether a key or a menu item asked for it.
    enum Route {
        /// Posted for whichever window or service handles it.
        case notification(Notification.Name)
        case debugger(DebugCommand)
        /// Runs in the text view that has the keyboard.
        case editor
    }

    var route: Route {
        switch self {
        case .commandPalette: .notification(.commandPalette)
        case .projectSearch: .notification(.openProjectSearch)
        case .save: .notification(.saveFile)
        case .openFolder: .notification(.openFolder)
        case .settings: .notification(.openSettings)
        case .toggleTerminal: .notification(.toggleTerminal)
        case .closeTab: .notification(.closeTab)
        case .nextTab: .notification(.nextTab)
        case .previousTab: .notification(.previousTab)
        case .restartLSP: .notification(.restartCurrentLSP)
        case .focusAIChat: .notification(.focusAIChat)
        case .sendSelectionToAI: .notification(.sendSelectionToAI)
        case .inlineAIEdit: .notification(.inlineAIEdit)
        case .runLastBuild: .notification(.runLastBuildCommand)
        case .debugContinue: .debugger(.resume)
        case .debugPause: .debugger(.pause)
        case .debugStepOver: .debugger(.stepOver)
        case .debugStepIn: .debugger(.stepIn)
        case .debugStepOut: .debugger(.stepOut)
        case .debugStop: .debugger(.stop)
        default: .editor
        }
    }

    /// The remappable command behind a menu item. Editor and debugger items
    /// use the command id as their name; nothing posts those names.
    static func behindMenuItem(_ name: Notification.Name) -> KeybindingAction? {
        KeybindingAction(rawValue: name.rawValue) ?? allCases.first {
            if case .notification(name) = $0.route { true } else { false }
        }
    }
}

/// What choosing a menu item does.
@MainActor
enum MenuCommand {
    static func perform(
        _ name: Notification.Name, userInfo: [String: Any]? = nil, keyWindow: NSWindow? = NSApp.keyWindow,
        openWindow: () -> Void = {}
    ) {
        // Command-W in Settings closes Settings, not a tab in the window behind it.
        if name == .closeTab, let keyWindow, !keyWindow.isProjectWindow,
           keyWindow.sheetParent == nil, keyWindow.styleMask.contains(.closable) {
            keyWindow.performClose(nil)
            return
        }
        if name == .findNext || name == .findPrevious, !FindReplaceView.isOpen {
            ProjectWindows.shared.send(.findInFile)
            return
        }
        switch KeybindingAction.behindMenuItem(name)?.route {
        case .debugger(let command):
            command.perform()
        case .editor:
            guard let action = KeybindingAction.behindMenuItem(name),
                  let textView = keyWindow?.firstResponder as? NSTextView,
                  let editor = textView.delegate as? NativeCodeEditorView.Coordinator,
                  editor.perform(action, in: textView) else {
                NSSound.beep()
                return
            }
        case .notification, nil:
            ProjectWindows.shared.send(name, userInfo: userInfo, openWindow: openWindow)
        }
    }
}

/// A button that runs a command in the front project window. Dim when there is
/// no project window and the command does not open one.
struct WindowCommandButton: View {
    let title: String
    let name: Notification.Name
    var userInfo: [String: Any]?
    @ObservedObject private var windows = ProjectWindows.shared
    @Environment(\.openWindow) private var openWindow

    init(_ title: String, _ name: Notification.Name, userInfo: [String: Any]? = nil) {
        self.title = title
        self.name = name
        self.userInfo = userInfo
    }

    var body: some View {
        Button(title) {
            MenuCommand.perform(name, userInfo: userInfo) { openWindow(value: String?.none) }
        }
        .disabled(!windows.canTake(name))
    }
}

/// A menu item named by the shortcut catalog. A command that Settings can
/// remap shows the key it has now, so the menu never advertises a dead one.
struct CommandMenuItem: View {
    let name: Notification.Name
    let defaultKey: CommandKey?
    @ObservedObject var keybindings: KeybindingsManager = .shared

    var body: some View {
        if FeatureFlags.shared.isNotificationVisible(name) {
            WindowCommandButton(CommandLabel.menuLabel(name) ?? name.rawValue, name)
                .keyboardShortcut(key?.keyboardShortcut)
        }
    }

    private var key: CommandKey? {
        guard let action = KeybindingAction.behindMenuItem(name) else { return defaultKey }
        assert(
            KeybindingsManager.defaultBinding(for: action)?.keystroke == defaultKey,
            "\(name.rawValue) writes a different default key from KeybindingsManager.defaults"
        )
        return keybindings.binding(for: action)?.keystroke
    }
}

extension CommandKey {
    init?(key: String, modifiers: EventModifiers) {
        var flags: NSEvent.ModifierFlags = []
        if modifiers.contains(.command) { flags.insert(.command) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.control) { flags.insert(.control) }
        self.init(key: key, flags: flags)
    }

    /// The same key for a menu item; nil for a key menus cannot show.
    var keyboardShortcut: KeyboardShortcut? {
        var flags: EventModifiers = []
        if modifiers.contains(.cmd) { flags.insert(.command) }
        if modifiers.contains(.alt) { flags.insert(.option) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.ctrl) { flags.insert(.control) }
        return keyEquivalent.map { KeyboardShortcut($0, modifiers: flags) }
    }

    private var keyEquivalent: KeyEquivalent? {
        if key.count == 1 { return key.first.map { KeyEquivalent($0) } }
        if key.hasPrefix("f"), let number = Int(key.dropFirst()),
           let scalar = UnicodeScalar(NSF1FunctionKey + number - 1) {
            return KeyEquivalent(Character(scalar))
        }
        return Self.namedKeyEquivalents[key]
    }

    private static let namedKeyEquivalents: [String: KeyEquivalent] = [
        "plus": "+", "space": .space, "tab": .tab, "enter": .return, "escape": .escape,
        "backspace": .delete, "delete": .deleteForward, "home": .home, "end": .end,
        "pageup": .pageUp, "pagedown": .pageDown,
        "up": .upArrow, "down": .downArrow, "left": .leftArrow, "right": .rightArrow
    ]
}
