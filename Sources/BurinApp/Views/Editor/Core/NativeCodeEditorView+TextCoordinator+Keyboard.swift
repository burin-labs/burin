//
//  NativeCodeEditorView+TextCoordinator+Keyboard.swift
//  burin
//
//  Keyboard event routing for the text-view coordinator: the top-level
//  `handleKeyDown` dispatcher, pending-chord handling (`⌘K` prefix), the
//  esc/option-paste special keys, autocomplete/ghost-text navigation, and
//  the full keybinding-action switch that maps user-configured shortcuts
//  to editor commands.
//

import AppKit
import SwiftUI

extension NativeCodeEditorView.Coordinator {
    @discardableResult
    func handleKeyDown(_ event: NSEvent, in textView: NSTextView) -> Bool {
        cancelHoverTimer()
        HoverTooltipWindow.dismiss()

        if handlePendingChord(event, in: textView) { return true }
        if handleAutocompleteNavigation(event) { return true }
        if handleNextEditKeys(event, in: textView) { return true }
        if handleGhostTextKeys(event, in: textView) { return true }
        if handleSpecialKeys(event, in: textView) { return true }
        if handleKeybindingAction(event, in: textView) { return true }
        return false
    }

    private func handlePendingChord(_ event: NSEvent, in textView: NSTextView) -> Bool {
        guard let pendingChord else {
            if isCommandKPrefix(event), canStartSkipNextOccurrenceChord(in: textView) {
                self.pendingChord = .commandK
                return true
            }
            return false
        }
        self.pendingChord = nil
        switch pendingChord {
        case .commandK where isCommandD(event):
            skipNextOccurrence(in: textView)
            return true
        default:
            return false
        }
    }

    private func canStartSkipNextOccurrenceChord(in textView: NSTextView) -> Bool {
        let focusBinding = MainActor.assumeIsolated {
            (keybindingsManager ?? .shared).binding(for: .focusAIChat)
        }
        let focusUsesCommandK = focusBinding?.key.lowercased() == "k"
            && focusBinding?.modifierFlags.intersection([.command, .shift, .option, .control]) == .command
        if !focusUsesCommandK {
            return true
        }
        let ranges = textView.burinSelectedRanges
        return ranges.count > 1 || ranges.contains { $0.length > 0 }
    }

    private func isCommandKPrefix(_ event: NSEvent) -> Bool {
        event.charactersIgnoringModifiers?.lowercased() == "k"
            && event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command
    }

    private func isCommandD(_ event: NSEvent) -> Bool {
        event.charactersIgnoringModifiers?.lowercased() == "d"
            && event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command
    }

    private func handleSpecialKeys(_ event: NSEvent, in textView: NSTextView) -> Bool {
        if event.keyCode == 49 && event.modifierFlags.contains(.control) {
            requestCompletions()
            return true
        }
        if event.keyCode == 53 {
            autocompletePopup.dismiss()
            dismissGhostText()
            if collapseExtraSelections(in: textView) {
                return true
            }
            return true
        }
        if event.keyCode == 9 && event.modifierFlags.contains(.command) && !event.modifierFlags.contains(.shift) {
            textView.paste(nil)
            return true
        }
        return false
    }

    private func handleAutocompleteNavigation(_ event: NSEvent) -> Bool {
        guard autocompletePopup.isVisible else { return false }
        switch event.keyCode {
        case 125:
            autocompletePopup.moveSelection(by: 1)
            return true
        case 126:
            autocompletePopup.moveSelection(by: -1)
            return true
        case 36, 48:
            autocompletePopup.acceptCurrent()
            return true
        case 53:
            autocompletePopup.dismiss()
            return true
        default:
            return false
        }
    }

    private func handleGhostTextKeys(_ event: NSEvent, in textView: NSTextView) -> Bool {
        guard ghostText != nil else { return false }
        if event.keyCode == 48, event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]) {
            guard isGhostTextStillValid(in: textView) else {
                dismissGhostText(reason: .superseded)
                return false
            }
            acceptGhostText(in: textView)
            return true
        }
        if event.keyCode == 53 {
            dismissGhostText()
            return true
        }
        dismissGhostText()
        return false
    }

    private func handleKeybindingAction(_ event: NSEvent, in textView: NSTextView) -> Bool {
        guard let action = MainActor.assumeIsolated({ (keybindingsManager ?? .shared).matchAction(for: event) }) else {
            return false
        }
        return perform(action, in: textView)
    }

    // Runs a command here, whether a key or a menu item asked for it. Returns
    // false when it needs a saved file and there is none.
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func perform(_ action: KeybindingAction, in textView: NSTextView) -> Bool {
        let changesOnePlace: Set<KeybindingAction> = [
            .toggleLineComment, .deleteLine, .duplicateLine, .moveLineUp, .moveLineDown, .indentLines, .outdentLines,
            .deleteToBeginningOfLine, .deleteToEndOfLine, .joinLines, .insertLineAbove, .insertLineBelow
        ]
        if changesOnePlace.contains(action) { collapseExtraSelections(in: textView) }
        let pos = textView.lspPosition(at: textView.selectedRange.location)
        // Counted from 0, as folds are.
        let cursorLine = MainActor.assumeIsolated { lineIndex.line(at: textView.selectedRange().location) }

        switch action {
        case .gotoDefinition:
            guard let filePath else { return false }
            editorActionHandler?(.gotoDefinition(path: filePath, line: pos.line, character: pos.character))
            return true
        case .peekDefinition:
            guard let filePath else { return false }
            editorActionHandler?(.peekDefinition(path: filePath, line: pos.line, character: pos.character))
            return true
        case .findReferences:
            guard let filePath else { return false }
            editorActionHandler?(.findReferences(path: filePath, line: pos.line, character: pos.character))
            return true
        case .renameSymbol:
            guard let filePath else { return false }
            editorActionHandler?(.renameSymbol(path: filePath, line: pos.line, character: pos.character))
            return true
        case .quickInfo:
            guard let filePath else { return false }
            editorActionHandler?(.hoverInfo(path: filePath, line: pos.line, character: pos.character))
            return true
        case .toggleLineComment:
            toggleLineComment(in: textView)
            return true
        case .deleteLine:
            deleteLine(in: textView)
            return true
        case .duplicateLine:
            duplicateLine(in: textView)
            return true
        case .moveLineUp:
            moveLines(direction: .up, in: textView)
            return true
        case .moveLineDown:
            moveLines(direction: .down, in: textView)
            return true
        case .selectLine:
            expandSelectionsToLines(in: textView)
            return true
        case .selectNextOccurrence:
            addNextOccurrence(in: textView)
            return true
        case .skipNextOccurrence:
            skipNextOccurrence(in: textView)
            return true
        case .selectAllOccurrences:
            selectAllOccurrences(in: textView)
            return true
        case .foldAtCursor:
            if let fold = foldRanges.first(where: { $0.startLine == cursorLine }),
               !foldedLines.contains(fold.startLine) {
                gutterView?.onFoldToggle?(fold.startLine)
            }
            return true
        case .unfoldAtCursor:
            if foldedLines.contains(cursorLine) {
                gutterView?.onFoldToggle?(cursorLine)
            }
            return true
        case .indentLines:
            indentSelection(in: textView)
            return true
        case .outdentLines:
            outdentSelection(in: textView)
            return true
        case .deleteToBeginningOfLine:
            deleteToBeginningOfLine(in: textView)
            return true
        case .deleteToEndOfLine:
            deleteToEndOfLine(in: textView)
            return true
        case .joinLines:
            joinLines(in: textView)
            return true
        case .insertLineAbove:
            insertLineAbove(in: textView)
            return true
        case .insertLineBelow:
            insertLineBelow(in: textView)
            return true
        case .addCursorAbove:
            addCaretVertically(.up, in: textView)
            return true
        case .addCursorBelow:
            addCaretVertically(.down, in: textView)
            return true
        case .columnSelectAbove:
            extendColumnSelection(.up, in: textView)
            return true
        case .columnSelectBelow:
            extendColumnSelection(.down, in: textView)
            return true
        case .toggleBreakpoint:
            breakpointCommandHandler?(cursorLine + 1)
            return true
        default:
            switch action.route {
            case .notification(let name): NotificationCenter.default.post(name: name, object: nil)
            case .debugger(let command): MainActor.assumeIsolated { command.perform() }
            case .editor: return false
            }
            return true
        }
    }
}
