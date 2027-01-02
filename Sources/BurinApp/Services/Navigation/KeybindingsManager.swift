//
//  KeybindingsManager.swift
//  burin
//
//  Configurable keyboard shortcut system. Defaults match VS Code conventions.
//  User overrides are persisted to `~/.burin/keybindings.json` in a
//  VS Code-compatible schema so users can paste their existing VS Code file
//  and have it Just Work.
//

import Foundation
import AppKit
import BurinCore

// MARK: - Keybinding Action

/// A remappable desktop command.
///
/// The raw value is the canonical `burin.*` id — the identifier that travels in
/// `~/.burin/keybindings.json` — and deliberately not a display label. What the
/// user reads is `displayName`, which projects the shortcut catalog, so a
/// command's name has one owner and cannot drift from the menu bar, the command
/// palette, or the help center (#6365).
enum KeybindingAction: String, CaseIterable, Codable, Sendable {
    case gotoDefinition = "burin.gotoDefinition"
    case peekDefinition = "burin.peekDefinition"
    case findReferences = "burin.findReferences"
    case renameSymbol = "burin.renameSymbol"
    case quickInfo = "burin.showHover"
    case commandPalette = "burin.openCommandPalette"
    case projectSearch = "burin.openProjectSearch"
    case save = "burin.saveFile"
    case openFolder = "burin.openFolder"
    case settings = "burin.openSettings"
    case toggleTerminal = "burin.toggleTerminal"
    case closeTab = "burin.closeTab"
    case nextTab = "burin.nextTab"
    case previousTab = "burin.previousTab"
    case restartLSP = "burin.restartLanguageServer"
    case focusAIChat = "burin.focusAIChat"
    case sendSelectionToAI = "burin.sendSelectionToAI"
    case inlineAIEdit = "burin.inlineAIEdit"
    case runLastBuild = "burin.runLastBuild"
    // Editor editing actions
    case toggleLineComment = "burin.editor.toggleLineComment"
    case deleteLine = "burin.editor.deleteLine"
    case duplicateLine = "burin.editor.duplicateLine"
    case moveLineUp = "burin.editor.moveLineUp"
    case moveLineDown = "burin.editor.moveLineDown"
    case selectLine = "burin.editor.selectLine"
    case selectNextOccurrence = "burin.editor.addNextMatch"
    case skipNextOccurrence = "burin.editor.skipNextMatch"
    case selectAllOccurrences = "burin.editor.selectAllMatches"
    case toggleBreakpoint = "burin.toggleBreakpoint"
    case foldAtCursor = "burin.editor.fold"
    case unfoldAtCursor = "burin.editor.unfold"
    case indentLines = "burin.editor.indentLines"
    case outdentLines = "burin.editor.outdentLines"
    case deleteToBeginningOfLine = "burin.editor.deleteAllLeft"
    case deleteToEndOfLine = "burin.editor.deleteAllRight"
    case joinLines = "burin.editor.joinLines"
    case insertLineAbove = "burin.editor.insertLineAbove"
    case insertLineBelow = "burin.editor.insertLineBelow"
    // Multi-cursor actions
    case addCursorAbove = "burin.editor.addCursorAbove"
    case addCursorBelow = "burin.editor.addCursorBelow"
    case columnSelectAbove = "burin.editor.columnSelectAbove"
    case columnSelectBelow = "burin.editor.columnSelectBelow"
    // Debugger
    case debugContinue = "burin.debugContinue"
    case debugPause = "burin.debugPause"
    case debugStepOver = "burin.debugStepOver"
    case debugStepIn = "burin.debugStepIn"
    case debugStepOut = "burin.debugStepOut"
    case debugStop = "burin.debugStop"

    /// What the user reads for this command, from the shortcut catalog.
    var displayName: String {
        CommandLabel.name(commandId: rawValue) ?? rawValue
    }

    /// Groups in the Settings shortcut list, in the order it shows them.
    enum Category: String, CaseIterable {
        case editor = "Editor"
        case navigation = "Navigation"
        case debugging = "Debugging"
        case files = "Files"
        case system = "System"
        case ai = "AI"
    }

    var category: Category {
        switch self {
        case .gotoDefinition, .peekDefinition, .findReferences, .renameSymbol, .quickInfo:
            return .editor
        case .toggleLineComment, .deleteLine, .duplicateLine, .moveLineUp, .moveLineDown,
             .selectLine, .selectNextOccurrence, .selectAllOccurrences,
             .foldAtCursor, .unfoldAtCursor, .indentLines, .outdentLines,
             .deleteToBeginningOfLine, .deleteToEndOfLine, .joinLines,
             .insertLineAbove, .insertLineBelow,
             .skipNextOccurrence, .addCursorAbove, .addCursorBelow,
             .columnSelectAbove, .columnSelectBelow:
            return .editor
        case .commandPalette, .projectSearch, .openFolder, .settings:
            return .navigation
        case .toggleBreakpoint, .debugContinue, .debugPause, .debugStepOver, .debugStepIn, .debugStepOut, .debugStop:
            return .debugging
        case .save, .closeTab, .nextTab, .previousTab:
            return .files
        case .toggleTerminal, .restartLSP:
            return .system
        case .focusAIChat, .sendSelectionToAI, .inlineAIEdit, .runLastBuild:
            return .ai
        }
    }
}

// MARK: - Keybindings Manager

@MainActor
class KeybindingsManager: ObservableObject {
    static let shared = KeybindingsManager()

    @Published private var customization: KeybindingCustomization
    @Published private(set) var errorMessage: String?

    var bindings: [Keybinding] {
        customization.bindings.compactMap { binding in
            KeybindingAction(rawValue: binding.commandId).map { Keybinding(keystroke: binding.key, action: $0) }
        }
    }
    var inactiveEntries: [KeybindingCustomization.InactiveEntry] { customization.inactiveEntries }
    var userEntries: [KeybindingEntry] { customization.entries }

    nonisolated static let defaults: [Keybinding] = [
        // Editor
        Keybinding(key: "f12", modifiers: 0, action: .gotoDefinition),
        Keybinding(key: "f12", modifiers: NSEvent.ModifierFlags.option.rawValue, action: .peekDefinition),
        Keybinding(key: "f12", modifiers: NSEvent.ModifierFlags.shift.rawValue, action: .findReferences),
        Keybinding(key: "f2", modifiers: 0, action: .renameSymbol),
        Keybinding(key: "i", modifiers: NSEvent.ModifierFlags.command.rawValue, action: .quickInfo),
        // Navigation
        Keybinding(key: "p", modifiers: NSEvent.ModifierFlags.command.rawValue, action: .commandPalette),
        Keybinding(key: "f", modifiers: NSEvent.ModifierFlags([.command, .shift]).rawValue, action: .projectSearch),
        Keybinding(key: "o", modifiers: NSEvent.ModifierFlags.command.rawValue, action: .openFolder),
        Keybinding(key: ",", modifiers: NSEvent.ModifierFlags.command.rawValue, action: .settings),
        // Files
        Keybinding(key: "s", modifiers: NSEvent.ModifierFlags.command.rawValue, action: .save),
        Keybinding(key: "w", modifiers: NSEvent.ModifierFlags.command.rawValue, action: .closeTab),
        Keybinding(key: "]", modifiers: NSEvent.ModifierFlags([.command, .shift]).rawValue, action: .nextTab),
        Keybinding(key: "[", modifiers: NSEvent.ModifierFlags([.command, .shift]).rawValue, action: .previousTab),
        // System
        // Command-` is the system's key for the next window.
        Keybinding(key: "`", modifiers: NSEvent.ModifierFlags.control.rawValue, action: .toggleTerminal),
        Keybinding(key: "r", modifiers: NSEvent.ModifierFlags([.command, .shift]).rawValue, action: .restartLSP),
        // Editor editing
        Keybinding(key: "/", modifiers: NSEvent.ModifierFlags.command.rawValue, action: .toggleLineComment),
        Keybinding(key: "k", modifiers: NSEvent.ModifierFlags([.command, .shift]).rawValue, action: .deleteLine),
        // Shift+Option+Down, as in VS Code ("Copy Line Down"). Cmd+Shift+D is
        // the Diff view and Cmd+Control+D is the system Look Up shortcut, live
        // in every Cocoa text view — including this editor.
        Keybinding(key: "down", modifiers: NSEvent.ModifierFlags([.shift, .option]).rawValue, action: .duplicateLine),
        Keybinding(key: "up", modifiers: NSEvent.ModifierFlags.option.rawValue, action: .moveLineUp),
        Keybinding(key: "down", modifiers: NSEvent.ModifierFlags.option.rawValue, action: .moveLineDown),
        // Displaced from Cmd+L, which now opens the chat. Select Line owns
        // Cmd+L in both VS Code and Zed and has no second convention to fall
        // back on; Cursor made the same trade. Cmd+Shift+I is simply the chord
        // that freed up when inline editing moved to Cmd+K.
        Keybinding(
            key: "i",
            modifiers: NSEvent.ModifierFlags([.command, .shift]).rawValue,
            action: .selectLine
        ),
        Keybinding(key: "d", modifiers: NSEvent.ModifierFlags.command.rawValue, action: .selectNextOccurrence),
        Keybinding(key: "l", modifiers: NSEvent.ModifierFlags([.command, .shift]).rawValue, action: .selectAllOccurrences),
        // F9, as in VS Code and Cursor. Cmd+B (the previous default) is the AI
        // sidebar toggle and Cmd+\ is Split Editor Right, both menu items that
        // win the chord outright (#6246).
        Keybinding(key: "f9", modifiers: 0, action: .toggleBreakpoint),
        // Xcode's step keys. VS Code's F11 is Show Desktop on a Mac, so it
        // would never arrive here.
        Keybinding(key: "f5", modifiers: 0, action: .debugContinue),
        Keybinding(key: "y", modifiers: NSEvent.ModifierFlags([.command, .control]).rawValue, action: .debugPause),
        Keybinding(key: "f6", modifiers: 0, action: .debugStepOver),
        Keybinding(key: "f7", modifiers: 0, action: .debugStepIn),
        Keybinding(key: "f8", modifiers: 0, action: .debugStepOut),
        Keybinding(key: "f5", modifiers: NSEvent.ModifierFlags.shift.rawValue, action: .debugStop),
        Keybinding(key: "]", modifiers: NSEvent.ModifierFlags([.command, .option]).rawValue, action: .foldAtCursor),
        Keybinding(key: "[", modifiers: NSEvent.ModifierFlags([.command, .option]).rawValue, action: .unfoldAtCursor),
        Keybinding(key: "]", modifiers: NSEvent.ModifierFlags.command.rawValue, action: .indentLines),
        Keybinding(key: "[", modifiers: NSEvent.ModifierFlags.command.rawValue, action: .outdentLines),
        Keybinding(key: "backspace", modifiers: NSEvent.ModifierFlags.command.rawValue, action: .deleteToBeginningOfLine),
        Keybinding(key: "k", modifiers: NSEvent.ModifierFlags.control.rawValue, action: .deleteToEndOfLine),
        Keybinding(key: "j", modifiers: NSEvent.ModifierFlags.command.rawValue, action: .joinLines),
        Keybinding(key: "enter", modifiers: NSEvent.ModifierFlags([.command, .shift]).rawValue, action: .insertLineAbove),
        Keybinding(key: "enter", modifiers: NSEvent.ModifierFlags.command.rawValue, action: .insertLineBelow),
        // Multi-cursor
        Keybinding(
            key: "up",
            modifiers: NSEvent.ModifierFlags([.command, .option]).rawValue,
            action: .addCursorAbove
        ),
        Keybinding(
            key: "down",
            modifiers: NSEvent.ModifierFlags([.command, .option]).rawValue,
            action: .addCursorBelow
        ),
        Keybinding(
            key: "up",
            modifiers: NSEvent.ModifierFlags([.command, .option, .shift]).rawValue,
            action: .columnSelectAbove
        ),
        Keybinding(
            key: "down",
            modifiers: NSEvent.ModifierFlags([.command, .option, .shift]).rawValue,
            action: .columnSelectBelow
        ),
        // Assistant. Cmd+L opens the chat and Cmd+K edits in place, matching
        // Cursor and Windsurf. The previous mapping was not merely different,
        // it was inverted: Cmd+K means "edit in place" in Cursor and meant
        // "open the chat" here, so the chord landed on the wrong AI surface.
        Keybinding(key: "l", modifiers: NSEvent.ModifierFlags.command.rawValue, action: .focusAIChat),
        Keybinding(key: "l", modifiers: NSEvent.ModifierFlags([.command, .control]).rawValue, action: .sendSelectionToAI),
        Keybinding(key: "k", modifiers: NSEvent.ModifierFlags.command.rawValue, action: .inlineAIEdit),
        Keybinding(key: "b", modifiers: NSEvent.ModifierFlags([.command, .shift]).rawValue, action: .runLastBuild)
    ]

    /// The default binding used by static UI projections such as the command
    /// palette and documentation. Runtime input continues to use
    /// `binding(for:)`, which includes user overrides.
    nonisolated static func defaultBinding(for action: KeybindingAction) -> Keybinding? {
        defaults.first { $0.action == action }
    }

    static let singleHandProfile: [Keybinding] = [
        Keybinding(key: "f5", modifiers: 0, action: .openFolder),
        Keybinding(key: "f6", modifiers: 0, action: .commandPalette),
        Keybinding(key: "f7", modifiers: 0, action: .focusAIChat),
        Keybinding(key: "f8", modifiers: 0, action: .projectSearch),
        Keybinding(key: "f9", modifiers: 0, action: .nextTab),
        Keybinding(key: "f10", modifiers: 0, action: .previousTab),
        Keybinding(key: "f11", modifiers: 0, action: .save)
    ]

    init(fileStore: KeybindingFileStore = KeybindingFileStore()) {
        customization = KeybindingCustomization(
            store: fileStore,
            defaults: Self.defaults.map {
                EffectiveBinding(key: $0.keystroke, commandId: $0.action.commandId, source: .default)
            },
            resolveCommand: { KeybindingAction.from(commandId: $0)?.commandId }
        )
        reloadFromDisk()
    }

    func binding(for action: KeybindingAction) -> Keybinding? {
        // User overrides are appended after defaults in `bindings`, so the
        // last match is the active one — the one the user expects when they
        // remap an action through Settings or paste a binding from VS Code.
        bindings.last { $0.action == action }
    }

    /// Path to the user's keybindings.json file (whether or not it exists yet).
    var keybindingsFilePath: String { customization.filePath }

    /// Replace the binding for a given action. Any user override pointing at
    /// the same key combination is dropped first so the most recent action
    /// wins. Persists immediately.
    func updateBinding(action: KeybindingAction, key: String, modifiers: NSEvent.ModifierFlags) {
        guard let keystroke = CommandKey(key: key, flags: modifiers) else {
            errorMessage = KeybindingFileError.invalidAssignment.localizedDescription
            return
        }
        apply(.remap([Keybinding(keystroke: keystroke, action: action).assignment]))
    }

    func resetToDefaults() {
        apply(.reset)
    }

    func applySingleHandProfile() {
        apply(.remap(Self.singleHandProfile.map(\.assignment)))
    }

    func matchAction(for event: NSEvent) -> KeybindingAction? {
        guard let key = CommandKey(event: event),
              let binding = customization.bindings.first(where: { $0.key == key }) else { return nil }
        return KeybindingAction(rawValue: binding.commandId)
    }

    /// Re-read the file from disk. Useful after the user edits keybindings.json
    /// directly and returns to the app.
    func reloadFromDisk() {
        do {
            try customization.reload()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func prepareFileForEditing() -> Bool {
        do {
            try customization.apply(.ensureFile)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    private func apply(_ edit: KeybindingCustomization.Edit) -> Bool {
        do {
            try customization.apply(edit)
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}
