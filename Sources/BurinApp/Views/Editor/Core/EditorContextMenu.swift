//
//  EditorContextMenu.swift
//  burin
//
//  Right-click context menu for code navigation and editor actions.
//  Provides Go to Definition, Find References, Rename Symbol, and more.
//

import SwiftUI
import AppKit
import LSPClient

// MARK: - Context Menu Actions

enum EditorAction {
    case gotoDefinition(path: String, line: Int, character: Int)
    case peekDefinition(path: String, line: Int, character: Int)
    case findReferences(path: String, line: Int, character: Int)
    case renameSymbol(path: String, line: Int, character: Int)
    case hoverInfo(path: String, line: Int, character: Int)
    case openFile(path: String, line: Int)
    case captureHypothesis(path: String, line: Int, selectedText: String)
    case probeTypecheck(path: String, line: Int, selectedText: String)
}

// MARK: - Context Menu Builder

class EditorContextMenuBuilder {
    private let filePath: String
    private let onAction: (EditorAction) -> Void

    init(filePath: String, onAction: @escaping (EditorAction) -> Void) {
        self.filePath = filePath
        self.onAction = onAction
    }

    @MainActor
    func buildMenu(line: Int, character: Int, selectedText: String) -> NSMenu {
        let menu = NSMenu(title: "Editor")

        // Go to Definition (F12 / context menu)
        let defItem = NSMenuItem(title: String(localized: "Go to Definition"), action: #selector(Trampoline.gotoDefinition(_:)), keyEquivalent: "")
        defItem.representedObject = ActionPayload(
            action: .gotoDefinition(path: filePath, line: line, character: character),
            handler: onAction
        )
        defItem.target = Trampoline.shared
        menu.addItem(defItem)

        // Peek Definition (Alt+F12)
        let peekItem = NSMenuItem(title: String(localized: "Peek Definition"), action: #selector(Trampoline.peekDefinition(_:)), keyEquivalent: "")
        peekItem.representedObject = ActionPayload(
            action: .peekDefinition(path: filePath, line: line, character: character),
            handler: onAction
        )
        peekItem.target = Trampoline.shared
        menu.addItem(peekItem)

        // Find References (Shift+F12)
        let refsItem = NSMenuItem(title: String(localized: "Find All References"), action: #selector(Trampoline.findReferences(_:)), keyEquivalent: "")
        refsItem.representedObject = ActionPayload(
            action: .findReferences(path: filePath, line: line, character: character),
            handler: onAction
        )
        refsItem.target = Trampoline.shared
        menu.addItem(refsItem)

        // Rename Symbol (F2)
        let renameItem = NSMenuItem(title: String(localized: "Rename Symbol"), action: #selector(Trampoline.renameSymbol(_:)), keyEquivalent: "")
        renameItem.representedObject = ActionPayload(
            action: .renameSymbol(path: filePath, line: line, character: character),
            handler: onAction
        )
        renameItem.target = Trampoline.shared
        menu.addItem(renameItem)

        menu.addItem(NSMenuItem.separator())

        // Quick Info / Hover
        let hoverItem = NSMenuItem(title: String(localized: "Quick Info"), action: #selector(Trampoline.hoverInfo(_:)), keyEquivalent: "")
        hoverItem.representedObject = ActionPayload(
            action: .hoverInfo(path: filePath, line: line, character: character),
            handler: onAction
        )
        hoverItem.target = Trampoline.shared
        menu.addItem(hoverItem)

        menu.addItem(NSMenuItem.separator())

        if !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let captureItem = NSMenuItem(
                title: String(localized: "Capture hypothesis…"),
                action: #selector(Trampoline.captureHypothesis(_:)),
                keyEquivalent: ""
            )
            captureItem.representedObject = ActionPayload(
                action: .captureHypothesis(path: filePath, line: line + 1, selectedText: selectedText),
                handler: onAction
            )
            captureItem.target = Trampoline.shared
            menu.addItem(captureItem)

            let probeItem = NSMenuItem(
                title: String(localized: "Probe Typecheck Selection"),
                action: #selector(Trampoline.probeTypecheck(_:)),
                keyEquivalent: ""
            )
            probeItem.representedObject = ActionPayload(
                action: .probeTypecheck(path: filePath, line: line + 1, selectedText: selectedText),
                handler: onAction
            )
            probeItem.target = Trampoline.shared
            menu.addItem(probeItem)
            menu.addItem(NSMenuItem.separator())
        }

        // Standard edit operations
        let cutItem = NSMenuItem(title: String(localized: "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        cutItem.keyEquivalentModifierMask = .command
        menu.addItem(cutItem)

        let copyItem = NSMenuItem(title: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        copyItem.keyEquivalentModifierMask = .command
        menu.addItem(copyItem)

        let pasteItem = NSMenuItem(title: String(localized: "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        pasteItem.keyEquivalentModifierMask = .command
        menu.addItem(pasteItem)

        return menu
    }
}

// MARK: - Action Payload (for NSMenuItem representedObject)

private class ActionPayload {
    let action: EditorAction
    let handler: (EditorAction) -> Void

    init(action: EditorAction, handler: @escaping (EditorAction) -> Void) {
        self.action = action
        self.handler = handler
    }
}

// MARK: - Trampoline (NSMenuItem target that dispatches to closures)

@MainActor
private class Trampoline: NSObject {
    static let shared = Trampoline()

    @objc func gotoDefinition(_ sender: NSMenuItem) { dispatch(sender) }
    @objc func peekDefinition(_ sender: NSMenuItem) { dispatch(sender) }
    @objc func findReferences(_ sender: NSMenuItem) { dispatch(sender) }
    @objc func renameSymbol(_ sender: NSMenuItem) { dispatch(sender) }
    @objc func hoverInfo(_ sender: NSMenuItem) { dispatch(sender) }
    @objc func captureHypothesis(_ sender: NSMenuItem) { dispatch(sender) }
    @objc func probeTypecheck(_ sender: NSMenuItem) { dispatch(sender) }

    private func dispatch(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? ActionPayload else { return }
        payload.handler(payload.action)
    }
}

// MARK: - Position Calculation

extension NSTextView {
    /// Convert a UTF-16 offset to a 0-based LSP (line, character) position.
    func lspPosition(at charIndex: Int) -> (line: Int, character: Int) {
        let position = NativeEditorSelectionEngine.lineColumn(
            at: charIndex, in: string as NSString, lineStarts: burinLineStarts
        )
        return (position.line, position.column)
    }
}

extension NSString {
    private static let identifierCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_"))

    /// UTF-16 start of the identifier that ends at `location`; `location` when none does.
    func identifierStart(before location: Int) -> Int {
        var start = min(max(0, location), length)
        while start > 0, let scalar = Unicode.Scalar(character(at: start - 1)),
              Self.identifierCharacters.contains(scalar) {
            start -= 1
        }
        return start
    }
}
