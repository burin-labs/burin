//
//  NativeCodeEditorView+TextCoordinator+Observers.swift
//  burin
//
//  NSTextViewDelegate methods (text change, selection change, shouldChange
//  for CRDT routing) plus the long-form NotificationCenter wiring that
//  routes external editor commands (scroll-to-line, apply-inline-edit,
//  find-match highlighting, window focus transitions, …) into the
//  coordinator. Kept here to keep the Coordinator class body slim.
//

import AppKit
import LSPClient
import SwiftUI

extension NativeCodeEditorView.Coordinator {
    func textStorage(
        _ textStorage: NSTextStorage,
        didProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        guard editedMask.contains(.editedCharacters) else { return }
        // Who knows where the other carets belong now sets them again.
        textView?.selectionsWithCarets = nil
        lineIndex.applyEdit(editedRange: editedRange, changeInLength: delta, in: textStorage.mutableString)
        documentView?.textDidChange(in: editedRange, changeInLength: delta)
    }

    /// The editor's text as a native string, converted at most once per edit.
    var currentText: String {
        guard let storage = textView?.textStorage else { return "" }
        return lineIndex.text(of: storage)
    }

    var currentLineStarts: [Int] {
        guard let storage = textView?.textStorage else { return [0] }
        // While a batch of storage edits is open its changes are not reported yet.
        guard lineIndex.length == storage.length else {
            return NativeEditorSelectionEngine.lineStarts(in: storage.mutableString)
        }
        return lineIndex.starts
    }

    /// Another window, an agent, a rename or a formatter changed the document.
    func documentDidChange() {
        guard !isUpdatingFromTextView, let document else { return }
        takeDocumentText(document.content)
    }

    /// Not now: this editor is in the middle of an edit of its own.
    func catchUpSoon() {
        RunLoop.main.cancelPerform(#selector(catchUp), target: self, argument: nil)
        RunLoop.main.perform(#selector(catchUp), target: self, argument: nil, order: 0, modes: [.common])
    }

    @objc private func catchUp() {
        guard let textView, let document, !textView.hasMarkedText() else { return }
        if !currentText.isSameText(as: documentText) { sendTextToDocument() }
        takeDocumentText(document.content)
    }

    func takeDocumentText(_ newText: String) {
        // Text being composed is left alone. When it is committed it is merged.
        guard let textView, !isUpdatingFromTextView, !textView.hasMarkedText(),
              !documentText.isSameText(as: newText) else { return }
        guard currentText.isSameText(as: documentText) else { return catchUpSoon() }
        var changes: [TextReplacement] = []
        if let documentView {
            documentView.keepingPlace {
                changes = takeOutsideChange(newText)
                return changes
            }
        } else {
            changes = takeOutsideChange(newText)
        }
        if let first = changes.first, isGoingThroughHistory {
            // Show what it did. Other panes stay put.
            let firstChange = NSRange(location: first.range.location, length: first.text.utf16.count)
            textView.setSelectedRange(NSRange(location: NSMaxRange(firstChange), length: 0))
            textView.scrollRangeToVisible(firstChange)
        }
        invalidateHighlighting()
        if !foldedLines.isEmpty {
            applyFoldVisuals()
            lastAppliedFoldedLines = foldedLines
        }
        // Not now: this can run while SwiftUI is updating its views.
        DispatchQueue.main.async { [weak self] in
            self?.documentView?.syncLayoutToViewport()
            self?.applyHighlighting()
            self?.gutterView?.needsDisplay = true
        }
    }

    /// Makes the text view show `newText`, which came from outside: a reload, an
    /// agent, a rename, the other pane, undo. Only what differs is replaced.
    /// Returns what was replaced, first to last, by its place in the old text.
    @discardableResult
    func takeOutsideChange(_ newText: String) -> [TextReplacement] {
        guard let textView else { return [] }
        documentText = newText
        let changes = TextMerge.replacements(from: currentText, to: newText)
        guard !changes.isEmpty else { return [] }
        // Last first, so that each change's place still counts from the old text.
        let selections = textView.burinSelectedRanges.map { changes.reversed().reduce($0) { $0.moved(by: $1) } }
        isTakingOutsideChange = true
        textView.breakUndoCoalescing()
        if textView.shouldChangeText(inRanges: changes.map { NSValue(range: $0.range) }, replacementStrings: changes.map(\.text)) {
            textView.textStorage?.beginEditing()
            for change in changes.reversed() { textView.replaceCharacters(in: change.range, with: change.text) }
            textView.textStorage?.endEditing()
            textView.didChangeText()
        } else {
            textView.string = newText
        }
        textView.breakUndoCoalescing()
        textView.setBurinSelectedRanges(selections)
        isTakingOutsideChange = false
        return changes
    }

    private func sendTextToDocument() {
        guard textView != nil else { return }
        let content = currentText
        let base = documentText
        documentText = content
        isUpdatingFromTextView = true
        if let document { document.change(to: content, basedOn: base, by: lineIndex) } else { text = content }
        isUpdatingFromTextView = false
        if let document, !document.content.isSameText(as: content) { catchUpSoon() }
    }

    func textDidChange(_ notification: Notification) {
        guard textView != nil, !isTakingOutsideChange else { return }
        sendTextToDocument()
        let content = documentText
        detectFileIndentation(content)
        invalidateHighlighting()
        lastAppliedFoldedLines = []
        documentView?.syncLayoutToViewport()
        if !foldedLines.isEmpty {
            applyFoldVisuals()
        } else {
            cachedHiddenRanges = []
        }
        scheduleHighlighting()
        scheduleCompletion()
        activateNextEditPredictionIfNeeded(afterContent: content)
        gutterView?.needsDisplay = true
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        gutterView?.needsDisplay = true
        guard let textView else { return }
        let selectedRanges = textView.burinSelectedRanges
        textView.updateMultiSelectionAccessibility(selectedRanges)
        let primarySelection = selectedRanges.first ?? textView.selectedRange()
        if selectedRanges.count > 1 || primarySelection.length > 0 || primarySelection.location != ghostTextInsertionLocation {
            dismissGhostText()
        }
        closeCompletionsAwayFromTheirWord()
        validateNextEditSelection(selectedRanges)

        updateEditorStateProvider(from: textView, selections: selectedRanges)
        postCaret(hasMoved: true)
    }

    /// Not now: SwiftUI may still be putting the editor on screen.
    func takeKeyboardSoon() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let textView, let window = textView.window,
                  let request = selection?.takeKeyboardRequest(for: filePath) else { return }
            if !request.isFromClosingField, let field = window.firstResponder as? NSTextView,
               !(field is NativeEditorTextView), field.isEditable, !field.string.isEmpty { return }
            textView.takeKeyboard()
        }
    }

    /// An editor that has just come on screen has a caret too, or the status
    /// bar would keep the last file's.
    func postCaret(hasMoved: Bool) {
        guard let textView, let window = textView.window else { return }
        let cursor = textView.lspPosition(at: (textView.burinSelectedRanges.first ?? textView.selectedRange()).location)
        NotificationCenter.default.post(
            name: .editorCursorMoved,
            object: window,
            userInfo: ["line": cursor.line + 1, "column": cursor.character + 1, "filePath": filePath ?? "", "hasMoved": hasMoved]
        )
    }

    func updateEditorStateProvider(from textView: NSTextView, selections: [NSRange]) {
        let nsText = textView.string as NSString
        let normalized = NativeEditorSelectionEngine.normalizedRanges(selections, textLength: nsText.length)
        let editorSelections = normalized.map(EditorSelection.init(range:))
        let selectedText: String
        guard let primary = normalized.first,
              primary.length > 0,
              NSMaxRange(primary) <= nsText.length else {
            MainActor.assumeIsolated {
                guard !isBehindAnotherProject else { return }
                EditorStateProvider.shared.selections = editorSelections
                EditorStateProvider.shared.selectedText = ""
            }
            postSelectionsChanged(normalized)
            return
        }
        selectedText = nsText.substring(with: primary)
        MainActor.assumeIsolated {
            guard !isBehindAnotherProject else { return }
            EditorStateProvider.shared.selections = editorSelections
            EditorStateProvider.shared.selectedText = selectedText
        }
        postSelectionsChanged(normalized)
    }

    private func postSelectionsChanged(_ ranges: [NSRange]) {
        NotificationCenter.default.post(
            name: .editorSelectionsChanged,
            object: lineIndex,
            userInfo: [
                "ranges": ranges,
                "filePath": filePath ?? ""
            ]
        )
    }

    func textView(
        _ textView: NSTextView,
        shouldChangeTextIn affectedCharRange: NSRange,
        replacementString: String?
    ) -> Bool {
        guard !isTakingOutsideChange else { return true }
        captureNextEditSeed(
            affectedCharRange: affectedCharRange,
            replacementString: replacementString,
            in: textView
        )

        return true
    }

    /// Whether a command meant for the editor in use is not for this one.
    private var isBehindAnotherProject: Bool { textView?.window?.isBehindAnotherProject == true }

    /// Whether code from a reply goes here, and a question is about what is
    /// selected here: only in the editor last used.
    private var takesCommands: Bool { isFocusedPane && !isBehindAnotherProject }

    // swiftlint:disable:next function_body_length cyclomatic_complexity
    func installNotificationObservers() {
        notificationObservers.forEach(NotificationCenter.default.removeObserver(_:))
        notificationObservers.removeAll()

        // The `addObserver(forName:object:queue:using:)` block is `@Sendable`,
        // so touching the main-actor `Coordinator` inside it trips isolation
        // diagnostics. Every observer below is delivered on `.main`, so we
        // extract any needed `Sendable` values from the (non-Sendable)
        // `Notification` in the nonisolated block, then do the main-actor work
        // inside `MainActor.assumeIsolated` — a synchronous assertion (never a
        // thread change), so behavior is identical to a direct main-queue
        // observer.
        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .triggerSuggestions,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard self?.isBehindAnotherProject == false else { return }
                    self?.requestCompletions()
                }
            }
        )

        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .editorScrollToLine,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let line = notification.userInfo?["line"] as? Int
                let targetPath = notification.userInfo?["filePath"] as? String
                MainActor.assumeIsolated {
                    guard let self,
                          let textView = self.textView,
                          let line
                    else { return }
                    if let targetPath, targetPath != self.filePath { return }
                    self.scrollToLine(line, in: textView)
                }
            }
        )

        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .editorFlashLine,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let line = notification.userInfo?["line"] as? Int
                let targetPath = notification.userInfo?["filePath"] as? String
                MainActor.assumeIsolated {
                    guard let self,
                          let textView = self.textView,
                          let line
                    else { return }
                    if let targetPath, targetPath != self.filePath { return }
                    self.flashLine(line, in: textView)
                }
            }
        )

        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .getEditorSelection,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let textView = self.textView, self.takesCommands else { return }
                    let selectedRange = textView.selectedRange()
                    guard selectedRange.length > 0 else { return }
                    let selection = (textView.string as NSString).substring(with: selectedRange)
                    NotificationCenter.default.post(
                        name: .editorSelectionResult,
                        object: nil,
                        userInfo: [
                            "selection": selection,
                            "filePath": self.filePath ?? "",
                            "line": self.currentLine(in: textView)
                        ]
                    )
                }
            }
        )

        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .getEditorSelectionForInlineEdit,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let targetPath = notification.userInfo?["filePath"] as? String
                MainActor.assumeIsolated {
                    guard let self, let textView = self.textView, self.takesCommands else { return }
                    if let targetPath, targetPath != self.filePath { return }
                    let selectedRange = textView.selectedRange()
                    guard selectedRange.length > 0 else { return }
                    let selection = (textView.string as NSString).substring(with: selectedRange)
                    NotificationCenter.default.post(
                        name: .editorSelectionForInlineEdit,
                        object: nil,
                        userInfo: [
                            "selection": selection,
                            "range": selectedRange,
                            "filePath": self.filePath ?? ""
                        ]
                    )
                }
            }
        )

        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .applyInlineEdit,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                guard let acceptance = notification.object as? InlineEditService.Acceptance else { return }
                MainActor.assumeIsolated { self?.apply(acceptance) }
            }
        )

        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .applyCodeReplaceSelection,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let code = notification.userInfo?["code"] as? String
                MainActor.assumeIsolated {
                    guard let self, let textView = self.textView, let code, self.takesCommands else { return }
                    let selectedRange = textView.selectedRange()
                    guard selectedRange.length > 0 else { return }
                    if textView.shouldChangeText(in: selectedRange, replacementString: code) {
                        textView.replaceCharacters(in: selectedRange, with: code)
                        textView.didChangeText()
                    }
                }
            }
        )

        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .applyCodeInsertAtCursor,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let code = notification.userInfo?["code"] as? String
                MainActor.assumeIsolated {
                    guard let self, let textView = self.textView, let code, self.takesCommands else { return }
                    let insertionPoint = NSRange(location: textView.selectedRange().location, length: 0)
                    if textView.shouldChangeText(in: insertionPoint, replacementString: code) {
                        textView.replaceCharacters(in: insertionPoint, with: code)
                        textView.didChangeText()
                    }
                }
            }
        )

        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .scrollToFindMatch,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let shouldClear = notification.userInfo?["clear"] as? Bool == true
                let currentRange = notification.userInfo?["range"] as? NSRange
                let allRanges = notification.userInfo?["allRanges"] as? [NSRange]
                MainActor.assumeIsolated {
                    guard let self,
                          let textView = self.textView,
                          let layoutManager = textView.layoutManager
                    else { return }

                    let length = (textView.string as NSString).length
                    layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: length))

                    if shouldClear { return }

                    guard let currentRange, let allRanges else { return }

                    let matchColor = NSColor.systemYellow.withAlphaComponent(0.3)
                    for range in allRanges where NSMaxRange(range) <= length {
                        layoutManager.addTemporaryAttribute(.backgroundColor, value: matchColor, forCharacterRange: range)
                    }

                    let currentColor = NSColor.systemOrange.withAlphaComponent(0.5)
                    if NSMaxRange(currentRange) <= length {
                        layoutManager.addTemporaryAttribute(.backgroundColor, value: currentColor, forCharacterRange: currentRange)
                        textView.scrollRangeToVisible(currentRange)
                        textView.showFindIndicator(for: currentRange)
                    }
                }
            }
        )

        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .setEditorSelections,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let ranges = notification.userInfo?["ranges"] as? [NSRange]
                let targetPath = notification.userInfo?["filePath"] as? String
                MainActor.assumeIsolated {
                    guard let self,
                          let textView = self.textView,
                          let ranges
                    else { return }
                    if let targetPath, targetPath != self.filePath { return }
                    let selections = NativeEditorSelectionEngine.normalizedRanges(
                        ranges,
                        textLength: (textView.string as NSString).length
                    )
                    textView.setBurinSelectedRanges(selections)
                    if let primary = selections.first {
                        textView.scrollRangeToVisible(primary)
                    }
                    self.updateEditorStateProvider(from: textView, selections: selections)
                }
            }
        )

        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let windowID = (notification.object as? NSWindow).map(ObjectIdentifier.init)
                MainActor.assumeIsolated {
                    guard let self,
                          let windowID,
                          let currentWindow = self.textView?.window,
                          ObjectIdentifier(currentWindow) == windowID
                    else { return }
                    self.closeFloatingViews()
                    self.documentView?.clampScrollOffsetToDocumentBounds()
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self,
                                  let nextWindow = self.textView?.window,
                                  ObjectIdentifier(nextWindow) == windowID
                            else { return }
                            self.documentView?.synchronizeScrollViewChrome()
                        }
                    }
                }
            }
        )

        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let windowID = (notification.object as? NSWindow).map(ObjectIdentifier.init)
                MainActor.assumeIsolated {
                    guard let self,
                          let windowID,
                          let currentWindow = self.textView?.window,
                          ObjectIdentifier(currentWindow) == windowID
                    else { return }
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self,
                                  let nextWindow = self.textView?.window,
                                  ObjectIdentifier(nextWindow) == windowID
                            else { return }
                            self.refreshViewportAfterWindowActivation()
                        }
                    }
                }
            }
        )

        installAgentCursorObservers()
    }
}

typealias TextReplacement = (range: NSRange, text: String)

extension NSRange {
    /// Where the same text is once `change` has been made.
    func moved(by change: TextReplacement) -> NSRange {
        let added = change.text.utf16.count
        func moved(_ position: Int) -> Int {
            if position <= change.range.location { return position }
            if position >= NSMaxRange(change.range) { return position + added - change.range.length }
            return min(position, change.range.location + added)
        }
        let start = moved(location)
        return NSRange(location: start, length: max(0, moved(NSMaxRange(self)) - start))
    }
}
