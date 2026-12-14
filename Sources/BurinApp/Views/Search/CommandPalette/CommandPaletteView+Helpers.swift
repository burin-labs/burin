//
//  CommandPaletteView+Helpers.swift
//  burin
//

import SwiftUI
import AppKit

// MARK: - CommandPaletteView Actions & Key Handling

extension CommandPaletteView {

    func toggleMode() {
        mode = (mode == .files) ? .actions : .files
    }

    func moveSelection(by delta: Int) {
        let total = currentResultCount
        guard total > 0 else { return }
        state.selectedIndex = max(0, min(total - 1, state.selectedIndex + delta))
    }

    func executeSelected() {
        switch mode {
        case .files:
            let results = state.fileResults
            guard !results.isEmpty, state.selectedIndex < results.count else { return }
            openFile(results[state.selectedIndex])
        case .actions:
            let results = filteredActionResults
            guard !results.isEmpty, state.selectedIndex < results.count else { return }
            executeAction(results[state.selectedIndex])
        }
    }

    func openFile(_ match: FuzzyMatch) {
        selectedFilePath = match.path
        dismiss()
    }

    func executeAction(_ action: PaletteAction) {
        dismiss()
        // Check if this is an extension command
        if action.id.hasPrefix("ext."), let cmd = extensionCommands.first(where: { "ext.\($0.id)" == action.id }) {
            onExtensionCommand?(cmd)
            return
        }
        if let persona = action.persona {
            onAgentManifest?(persona)
            return
        }
        // Post after a short delay to allow the palette to close first
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            NotificationCenter.default.post(name: action.notification, object: nil)
        }
    }

    func dismiss() {
        state.searchText = ""
        mode = .files
        isPresented = false
    }

}

// MARK: - Native Text Field

/// `NSTextField`-backed text input for the command palette. We use a
/// representable rather than SwiftUI `TextField` primarily so that key
/// commands (arrow-up/down, escape, return) can be handled inline via the
/// field editor's `doCommand(by:)` instead of routing through a separate
/// `NSEvent` local monitor. Updates are delivered through an explicit
/// `onTextChange` closure, which the coordinator re-binds on every
/// `updateNSView` — never through an `@Binding` on the View struct — so the
/// callback always reaches the live ObservableObject.
struct CommandPaletteTextField: NSViewRepresentable {
    let text: String
    let placeholder: String
    let onTextChange: (String) -> Void
    let onSubmit: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTextChange: onTextChange,
                    onSubmit: onSubmit,
                    onMoveUp: onMoveUp,
                    onMoveDown: onMoveDown,
                    onCancel: onCancel)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = CommandPaletteNSTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.placeholderString = placeholder
        field.stringValue = text
        field.font = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .regular) + 3)
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.cell?.sendsActionOnEndEditing = false
        field.isAutomaticTextCompletionEnabled = false
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.update(onTextChange: onTextChange,
                                   onSubmit: onSubmit,
                                   onMoveUp: onMoveUp,
                                   onMoveDown: onMoveDown,
                                   onCancel: onCancel)
        if field.stringValue != text {
            field.stringValue = text
        }
        field.placeholderString = placeholder
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        private var onTextChange: (String) -> Void
        private var onSubmit: () -> Void
        private var onMoveUp: () -> Void
        private var onMoveDown: () -> Void
        private var onCancel: () -> Void

        init(onTextChange: @escaping (String) -> Void,
             onSubmit: @escaping () -> Void,
             onMoveUp: @escaping () -> Void,
             onMoveDown: @escaping () -> Void,
             onCancel: @escaping () -> Void) {
            self.onTextChange = onTextChange
            self.onSubmit = onSubmit
            self.onMoveUp = onMoveUp
            self.onMoveDown = onMoveDown
            self.onCancel = onCancel
        }

        func update(onTextChange: @escaping (String) -> Void,
                    onSubmit: @escaping () -> Void,
                    onMoveUp: @escaping () -> Void,
                    onMoveDown: @escaping () -> Void,
                    onCancel: @escaping () -> Void) {
            self.onTextChange = onTextChange
            self.onSubmit = onSubmit
            self.onMoveUp = onMoveUp
            self.onMoveDown = onMoveDown
            self.onCancel = onCancel
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            onTextChange(field.stringValue)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                onMoveUp()
                return true
            case #selector(NSResponder.moveDown(_:)):
                onMoveDown()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                onCancel()
                return true
            case #selector(NSResponder.insertNewline(_:)):
                onSubmit()
                return true
            default:
                return false
            }
        }
    }
}

/// Subclass so the field grabs first responder as soon as it's attached to
/// a window — the palette should be typeable the instant it appears.
final class CommandPaletteNSTextField: NSTextField {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.window?.makeFirstResponder(self)
            }
        }
    }
}
