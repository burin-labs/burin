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
    func undoManager(for view: NSTextView) -> UndoManager? { session.undoManager }

    /// The pane is going; its text stays with the session.
    func close() {
        let wasComposing = textView?.hasMarkedText() == true
        if wasComposing {
            session.isTakingOutsideChange = true
            textView?.unmarkText()
            session.isTakingOutsideChange = false
        }
        session.detach(self)
        guard wasComposing else { return }
        // Not now: SwiftUI is updating its views.
        DispatchQueue.main.async { self.sendTextToDocument() }
    }

    /// The editor's text as a native string, converted at most once per edit.
    var currentText: String {
        lineIndex.text(of: session.storage)
    }

    var currentLineStarts: [Int] {
        let storage = session.storage
        // While a batch of storage edits is open its changes are not reported yet.
        guard lineIndex.length == storage.length else {
            return NativeEditorSelectionEngine.lineStarts(in: storage.mutableString)
        }
        return lineIndex.starts
    }

    /// Makes the text view show `newText`, which came from outside: a reload, an
    /// agent, a rename, the other pane. Only what differs is replaced, as one
    /// undo step. Replacing everything unseen by the undo manager would leave
    /// earlier steps pointing at the wrong text.
    func takeOutsideChange(_ newText: String) {
        if let composing = session.composingPane, composing !== self { return composing.takeOutsideChange(newText) }
        guard let textView else { return }
        var target = newText
        let isComposing = textView.hasMarkedText()
        if isComposing {
            target = keepingComposition(in: newText)
            textView.inputContext?.discardMarkedText()
            textView.unmarkText()
        }
        session.documentText = newText
        if let change = TextDifference.replacement(from: currentText, to: target) {
            let selections = textView.burinSelectedRanges.map { $0.moved(by: change) }
            session.isTakingOutsideChange = true
            textView.breakUndoCoalescing()
            session.keepingPlaces {
                if textView.shouldChangeText(in: change.range, replacementString: change.text) {
                    textView.replaceCharacters(in: change.range, with: change.text)
                    textView.didChangeText()
                } else {
                    textView.string = target
                }
            }
            textView.breakUndoCoalescing()
            textView.setBurinSelectedRanges(selections)
            session.isTakingOutsideChange = false
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                for pane in session.panes where pane !== self { pane.refreshAfterEdit() }
            }
        }
        guard isComposing else { return }
        // The document lacks the composed characters. Not now: this can run
        // while SwiftUI is updating its views.
        DispatchQueue.main.async { [weak self] in self?.sendTextToDocument() }
    }

    /// `newText` with the characters being composed put where they now belong.
    private func keepingComposition(in newText: String) -> String {
        let documentText = session.documentText ?? ""
        guard let composed = TextDifference.replacement(from: documentText, to: currentText) else { return newText }
        guard let change = TextDifference.replacement(from: documentText, to: newText) else { return currentText }
        let isApart = NSMaxRange(composed.range) <= change.range.location
            || composed.range.location >= NSMaxRange(change.range)
        let place = NSRange(location: composed.range.location, length: 0).moved(by: change).location
        let merged = NSMutableString(string: newText)
        merged.replaceCharacters(in: NSRange(location: place, length: isApart ? composed.range.length : 0), with: composed.text)
        return String(merged)
    }

    private func sendTextToDocument() {
        let content = currentText
        session.documentText = content
        isUpdatingFromTextView = true
        text = content
        isUpdatingFromTextView = false
    }

    func textDidChange(_ notification: Notification) {
        guard textView != nil, !session.isTakingOutsideChange else { return }
        sendTextToDocument()
        for pane in session.panes {
            if pane !== self { pane.documentView?.returnToHeldPlace() }
            pane.refreshAfterEdit()
        }
        // Undo reports to the pane opened first, whichever is in use.
        let pane = session.focusedPane ?? self
        pane.scheduleCompletion()
        pane.activateNextEditPredictionIfNeeded(afterContent: currentText)
    }

    /// The text changed, in this pane or another.
    func refreshAfterEdit() {
        detectFileIndentation(currentText)
        invalidateHighlighting()
        lastAppliedFoldedLines = []
        documentView?.syncLayoutToViewport()
        if !foldedLines.isEmpty {
            applyFoldVisuals()
        } else {
            cachedHiddenRanges = []
        }
        scheduleHighlighting()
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
        validateNextEditSelection(selectedRanges)

        updateEditorStateProvider(from: textView, selections: selectedRanges)

        let cursor = textView.lspPosition(at: primarySelection.location)
        NotificationCenter.default.post(
            name: .editorCursorMoved,
            object: nil,
            userInfo: ["line": cursor.line + 1, "column": cursor.character + 1, "filePath": filePath ?? ""]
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
                EditorStateProvider.shared.selections = editorSelections
                EditorStateProvider.shared.selectedText = ""
            }
            postSelectionsChanged(normalized)
            return
        }
        selectedText = nsText.substring(with: primary)
        MainActor.assumeIsolated {
            EditorStateProvider.shared.selections = editorSelections
            EditorStateProvider.shared.selectedText = selectedText
        }
        postSelectionsChanged(normalized)
    }

    private func postSelectionsChanged(_ ranges: [NSRange]) {
        NotificationCenter.default.post(
            name: .editorSelectionsChanged,
            object: nil,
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
        guard !session.isTakingOutsideChange else { return true }
        for pane in session.panes where pane !== self { pane.documentView?.holdPlace() }
        captureNextEditSeed(
            affectedCharRange: affectedCharRange,
            replacementString: replacementString,
            in: textView
        )

        return true
    }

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
                MainActor.assumeIsolated { self?.requestCompletions() }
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
                    guard let self, let textView = self.textView else { return }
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
                    guard let self, let textView = self.textView else { return }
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
                queue: .main
            ) { [weak self] notification in
                let editedCode = notification.userInfo?["editedCode"] as? String
                let range = notification.userInfo?["range"] as? NSRange
                let targetPath = notification.userInfo?["filePath"] as? String
                MainActor.assumeIsolated {
                    guard let self,
                          let textView = self.textView,
                          let editedCode,
                          let range
                    else { return }
                    if let targetPath, targetPath != self.filePath { return }
                    if textView.shouldChangeText(in: range, replacementString: editedCode) {
                        textView.replaceCharacters(in: range, with: editedCode)
                        textView.didChangeText()
                    }
                }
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
                    guard let textView = self?.textView, let code else { return }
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
                    guard let textView = self?.textView, let code else { return }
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
                    self.captureAndPreserveFocusViewport()
                    self.documentView?.clampScrollOffsetToDocumentBounds()
                    self.restoreFocusViewportAfterDelay(count: 4, phase: 0, includeAnimationFrame: true)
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
                            self.restoreFocusViewportAfterDelay(count: 3, phase: 0, includeAnimationFrame: true)
                        }
                    }
                }
            }
        )

        installAgentCursorObservers()
    }
}
