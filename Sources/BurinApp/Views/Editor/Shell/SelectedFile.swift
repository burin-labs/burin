import Combine
import Observation

/// Which file the window shows, and its symbols.
///
/// Only a view that reads `path` in its body redraws when it changes. A
/// `@Binding` would redraw every view that passes it along.
@MainActor
@Observable
final class SelectedFile {
    var path: String? {
        didSet {
            if keyboardRequest?.path != path { keyboardRequest = nil }
            outline.show(path)
            // Here, not in a view's `onChange`: that waits while a command is being
            // carried out, and a window asking about the file would show another's text.
            guard path != oldValue else { return }
            cameWithItsPane = path != nil && path == splitState.fileInFocusedPane
            if let path { splitState.selectFile(path) }
        }
    }

    /// The pane showed the file already: the person moved into it. Back and
    /// forward leave that out.
    @ObservationIgnored private(set) var cameWithItsPane = false

    /// A file whose editor should have the keyboard as soon as it is on screen.
    struct KeyboardRequest {
        let path: String
        /// The person chose the file in a text field that closes, such as the
        /// command palette's. Otherwise a field with text in it keeps the keyboard.
        let isFromClosingField: Bool
    }

    @ObservationIgnored private(set) var keyboardRequest: KeyboardRequest?
    /// For an editor that is on screen already.
    @ObservationIgnored let keyboardRequested = PassthroughSubject<Void, Never>()

    /// Shows a file because the person asked for it, so what they type next goes
    /// there. What an agent, a debugger or a restored window shows sets `path`
    /// instead, and leaves the keyboard where it is.
    func open(_ newPath: String?, isFromClosingField: Bool = false) {
        keyboardRequest = newPath.map { KeyboardRequest(path: $0, isFromClosingField: isFromClosingField) }
        if path != newPath { path = newPath }
        if newPath != nil { keyboardRequested.send() }
    }

    func takeKeyboardRequest(for path: String?) -> KeyboardRequest? {
        guard let request = keyboardRequest, request.path == path else { return nil }
        keyboardRequest = nil
        return request
    }

    @ObservationIgnored let outline: DocumentOutline
    /// Its focused pane shows the selected file, whichever of the two changes.
    @ObservationIgnored let splitState = EditorSplitState()

    init(outline: DocumentOutline = DocumentOutline()) {
        self.outline = outline
        outline.didJump = { [weak self] in self?.open($0) }
        splitState.didFocus = { [weak self] in
            guard let self else { return }
            if let file = splitState.fileInFocusedPane {
                if path != file { path = file }
            } else if let path {
                splitState.selectFile(path)
            }
        }
        // Left for the new editor: the one it replaces is still on screen, and
        // would take the keyboard with it.
        splitState.didRearrange = { [weak self] in
            self?.keyboardRequest = self?.path.map { KeyboardRequest(path: $0, isFromClosingField: false) }
        }
    }
}
