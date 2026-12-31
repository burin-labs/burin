//
//  KeybindingAction+CommandID.swift
//  burin
//
//  Stable command IDs for the user-facing `keybindings.json`. Each
//  `KeybindingAction` carries its canonical `burin.*` ID as its raw value; in
//  addition we accept a handful of VS Code IDs
//  (`workbench.action.showCommands`, etc.) as aliases so a user can paste
//  their existing VS Code keybindings file and have it Just Work.
//

import Foundation

extension KeybindingAction {
    /// The canonical `burin.*` id, which is the raw value itself: one table,
    /// not two that can disagree.
    var commandId: String { rawValue }

    /// VS Code command IDs we accept as aliases when parsing
    /// `keybindings.json` so a pasted VS Code file works without edits.
    private static let vscodeAliases: [String: KeybindingAction] = [
        "workbench.action.showCommands": .commandPalette,
        "workbench.action.findInFiles": .projectSearch,
        "workbench.action.quickOpen": .projectSearch,
        "workbench.action.files.save": .save,
        "workbench.action.files.openFolder": .openFolder,
        "workbench.action.openSettings": .settings,
        "workbench.action.terminal.toggleTerminal": .toggleTerminal,
        "workbench.action.closeActiveEditor": .closeTab,
        "workbench.action.nextEditor": .nextTab,
        "workbench.action.previousEditor": .previousTab,
        "editor.action.revealDefinition": .gotoDefinition,
        "editor.action.peekDefinition": .peekDefinition,
        "editor.action.goToReferences": .findReferences,
        "editor.action.rename": .renameSymbol,
        "editor.action.showHover": .quickInfo,
        "editor.action.commentLine": .toggleLineComment,
        "editor.action.deleteLines": .deleteLine,
        "editor.action.copyLinesDownAction": .duplicateLine,
        "editor.action.moveLinesUpAction": .moveLineUp,
        "editor.action.moveLinesDownAction": .moveLineDown,
        "editor.action.addSelectionToNextFindMatch": .selectNextOccurrence,
        "editor.action.moveSelectionToNextFindMatch": .skipNextOccurrence,
        "editor.action.selectHighlights": .selectAllOccurrences,
        "editor.debug.action.toggleBreakpoint": .toggleBreakpoint,
        "editor.fold": .foldAtCursor,
        "editor.unfold": .unfoldAtCursor,
        "editor.action.indentLines": .indentLines,
        "editor.action.outdentLines": .outdentLines,
        "deleteAllLeft": .deleteToBeginningOfLine,
        "deleteAllRight": .deleteToEndOfLine,
        "editor.action.joinLines": .joinLines,
        "editor.action.insertLineBefore": .insertLineAbove,
        "editor.action.insertLineAfter": .insertLineBelow,
        "editor.action.insertCursorAbove": .addCursorAbove,
        "editor.action.insertCursorBelow": .addCursorBelow,
        "cursorColumnSelectUp": .columnSelectAbove,
        "cursorColumnSelectDown": .columnSelectBelow,
        "workbench.action.debug.continue": .debugContinue,
        "workbench.action.debug.pause": .debugPause,
        "workbench.action.debug.stepOver": .debugStepOver,
        "workbench.action.debug.stepInto": .debugStepIn,
        "workbench.action.debug.stepOut": .debugStepOut,
        "workbench.action.debug.stop": .debugStop
    ]

    /// Resolve a string identifier (Burin canonical ID or VS Code alias) back
    /// to an action. Returns nil for unknown commands so a stray entry in the
    /// user's keybindings.json is dropped silently rather than crashing the
    /// app.
    static func from(commandId: String) -> KeybindingAction? {
        KeybindingAction(rawValue: commandId) ?? vscodeAliases[commandId]
    }
}
