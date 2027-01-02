//
//  CodeDestination.swift
//  burin
//
//  Where the assistant's code goes in one window: the editor last used there,
//  or a new file. Commands go to that one editor. Sent to every editor, they
//  changed each file that happened to be visible.
//

import AppKit
import Combine
import SwiftUI

@MainActor
final class CodeDestination: ObservableObject {
    struct Selection {
        let text: String
        let range: NSRange
        let filePath: String?
    }

    /// For buttons. The methods below ask the editor itself.
    @Published private(set) var canInsert = false
    @Published private(set) var canReplace = false
    /// Files to create in this window.
    let newFiles = PassthroughSubject<(code: String, language: String), Never>()

    private struct Editor {
        weak var view: NativeEditorTextView?
    }
    /// The one in use last. When it closes, the one before it is next.
    private var editors: [Editor] = []
    private var isRefreshQueued = false

    /// An editor taken off the screen can live on for a while.
    private var editor: NativeEditorTextView? { editors.last { $0.view?.window != nil }?.view }

    func use(_ view: NativeEditorTextView) {
        editors.removeAll { $0.view == nil || $0.view === view }
        editors.append(Editor(view: view))
        refresh()
    }

    func remove(_ view: NativeEditorTextView) {
        editors.removeAll { $0.view == nil || $0.view === view }
        refresh()
    }

    /// Editors come and go while SwiftUI updates its views, when nothing may be
    /// published, so this waits for the next turn of the run loop.
    func refresh() {
        guard !isRefreshQueued else { return }
        isRefreshQueued = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isRefreshQueued = false
                let canInsert = self.editor?.isEditable == true
                let canReplace = canInsert && (self.editor?.selectedRange().length ?? 0) > 0
                if self.canInsert != canInsert { self.canInsert = canInsert }
                if self.canReplace != canReplace { self.canReplace = canReplace }
            }
        }
    }

    /// False if there was no editor to take it.
    func insert(_ code: String) -> Bool {
        guard let editor else { return false }
        return put(code, at: { NSRange(location: editor.selectedRange().location, length: 0) }, in: editor)
    }

    /// False if nothing was selected.
    func replaceSelection(with code: String) -> Bool {
        guard let editor, editor.selectedRange().length > 0 else { return false }
        return put(code, at: { editor.selectedRange() }, in: editor)
    }

    /// What is selected in the editor in use. Nothing if `lines` belongs to
    /// another editor.
    func selection(in lines: EditorLineIndex? = nil) -> Selection? {
        guard let editor, let coordinator = editor.editorCoordinator,
              lines == nil || lines === coordinator.lineIndex else { return nil }
        let range = editor.selectedRange()
        guard range.length > 0 else { return nil }
        return Selection(
            text: (editor.string as NSString).substring(with: range), range: range, filePath: coordinator.filePath
        )
    }

    /// The editor `lines` belongs to, for a field over it.
    func editor(with lines: EditorLineIndex) -> NativeEditorTextView? {
        editors.last { $0.view?.window != nil && $0.view?.editorCoordinator?.lineIndex === lines }?.view
    }

    private func put(_ code: String, at place: () -> NSRange, in editor: NativeEditorTextView) -> Bool {
        guard editor.isEditable else { return false }
        // What an input method is composing stays, as text.
        if editor.hasMarkedText() {
            editor.unmarkText()
            editor.inputContext?.discardMarkedText()
        }
        let range = place()
        let code = code.withLineBreaks(editor.string.lineBreak)
        guard editor.shouldChangeText(in: range, replacementString: code) else { return false }
        editor.replaceCharacters(in: range, with: code)
        editor.didChangeText()
        return true
    }
}

extension EnvironmentValues {
    /// The window's own. Nil outside an editor window.
    @Entry var codeDestination: CodeDestination?
}
