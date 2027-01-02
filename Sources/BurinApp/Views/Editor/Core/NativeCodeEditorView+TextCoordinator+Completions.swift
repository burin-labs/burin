//
//  NativeCodeEditorView+TextCoordinator+Completions.swift
//  burin
//
//  LSP autocomplete and inline ghost-text suggestion pipelines, including
//  debouncing, prefix filtering, the popup orchestration, and the inline
//  ghost-text overlay lifecycle (render, accept, dismiss, telemetry).
//

import AppKit
import LSPClient
import SwiftUI

extension NativeCodeEditorView.Coordinator {
    /// Takes away everything that floats beside the text, and the requests that
    /// would show more. It belongs to one file and one place in it.
    func closeFloatingViews() {
        completionDebounceTimer?.invalidate()
        ghostTextDebounceTimer?.invalidate()
        ghostTextService?.cancel()
        dismissGhostText()
        // Most editors never showed a list.
        if autocompletePopup.isInUse { autocompletePopup.dismiss() }
        cancelHoverTimer()
        cmdHoverDefinitionTask?.cancel()
        hoverEvalController?.close()
        if let window = textView?.window { HoverTooltipWindow.dismiss(in: window) }
    }

    /// The list completes the word it was asked for.
    func closeCompletionsAwayFromTheirWord() {
        guard let textView, autocompletePopup.isInUse else { return }
        let caret = textView.selectedRange
        guard caret.length == 0, caret.location <= (textView.string as NSString).length,
              (textView.string as NSString).identifierStart(before: caret.location) == completionWordStart else {
            return autocompletePopup.dismiss()
        }
    }

    /// Whether an answer about `place` in `path` still has somewhere to go.
    private func isStillAt(_ place: Int, in path: String) -> Bool {
        guard let textView, textView.window?.firstResponder === textView, filePath == path else { return false }
        return textView.selectedRange == NSRange(location: place, length: 0)
    }

    func scheduleCompletion() {
        guard let textView else { return }
        completionDebounceTimer?.invalidate()

        if autocompletePopup.isVisible {
            let text = textView.string as NSString
            let charIndex = textView.selectedRange.location
            if charIndex > 0 && charIndex <= text.length {
                completionWordStart = text.identifierStart(before: charIndex)
                let prefix = text.substring(with: NSRange(location: completionWordStart, length: charIndex - completionWordStart))
                if !autocompletePopup.filterItems(prefix: prefix) {
                    autocompletePopup.dismiss()
                }
                scheduleGhostText()
                return
            }
        }

        completionDebounceTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in
            DispatchQueue.main.async {
                self?.requestCompletions()
            }
        }

        scheduleGhostText()
    }

    func requestCompletions() {
        guard let textView, let path = filePath else { return }
        guard textView.burinSelectedRanges.count == 1 else {
            autocompletePopup.dismiss()
            return
        }

        autocompletePopup.cancelInFlightRequest()
        let charIndex = textView.selectedRange.location
        let text = textView.string as NSString
        let wordStart = text.identifierStart(before: charIndex)
        guard charIndex > 0, charIndex <= text.length,
              wordStart < charIndex || text.character(at: charIndex - 1) == 0x2E else {
            autocompletePopup.dismiss()
            return
        }
        completionWordStart = wordStart

        let pos = textView.lspPosition(at: charIndex)
        let currentPrefix = text.substring(with: NSRange(location: wordStart, length: charIndex - wordStart))
        let task = Task { @MainActor [self] in
            guard let textView = self.textView, !Task.isCancelled else { return }
            let items = await LSPManager.shared.completions(path: path, line: pos.line, character: pos.character)
            guard !Task.isCancelled, self.isStillAt(charIndex, in: path) else { return }
            let filtered = self.filterAndSort(items: items, prefix: currentPrefix)
            guard !filtered.isEmpty else {
                self.autocompletePopup.dismiss()
                return
            }
            self.autocompletePopup.show(
                items: filtered,
                near: textView,
                charIndex: charIndex,
                onAccept: { [weak self] item in self?.insertCompletion(item) },
                onDismiss: {}
            )
        }
        autocompletePopup.setCompletionTask(task)
    }

    private func filterAndSort(items: [LSPCompletionItem], prefix: String) -> [LSPCompletionItem] {
        guard !prefix.isEmpty else { return items }
        let wrappers = items.map { LSPCompletionItemWrapper(item: $0) }
        return FuzzyCompletionSorter.sortCompletions(items: wrappers, prefix: prefix).map(\.item)
    }

    func insertCompletion(_ item: LSPCompletionItem) {
        guard let textView else { return }
        let charIndex = textView.selectedRange.location
        let replaceRange = NSRange(location: completionWordStart, length: charIndex - completionWordStart)
        let insertText = item.insertText ?? item.label
        if textView.shouldChangeText(in: replaceRange, replacementString: insertText) {
            textView.replaceCharacters(in: replaceRange, with: insertText)
            textView.didChangeText()
        }
    }

    func scheduleGhostText() {
        ghostTextDebounceTimer?.invalidate()
        Task { @MainActor in
            ghostTextService?.cancel()
        }
        clearGhostTextDisplay()

        guard textView != nil,
              enableGhostText,
              UserDefaults.standard.bool(forKey: "enableGhostText"),
              !autocompletePopup.isVisible,
              nextEditChain == nil,
              textView?.burinSelectedRanges.count == 1 else { return }

        ghostTextDebounceTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
            DispatchQueue.main.async {
                self?.requestGhostText()
            }
        }
    }

    private func requestGhostText() {
        guard let textView else { return }
        guard enableGhostText,
              UserDefaults.standard.bool(forKey: "enableGhostText"),
              !autocompletePopup.isVisible,
              nextEditChain == nil,
              textView.burinSelectedRanges.count == 1 else { return }

        let content = textView.string
        let cursorPos = textView.selectedRange.location
        let path = filePath ?? "untitled"

        Task { @MainActor [self] in
            if self.ghostTextService == nil {
                self.ghostTextService = GhostTextService()
            }
            let projectRoot = ProjectStateManager.shared.projectRoot

            self.ghostTextService?.requestCompletion(
                content: content,
                cursorPosition: cursorPos,
                filePath: path,
                projectRoot: projectRoot
            ) { [weak self] suggestion in
                DispatchQueue.main.async {
                    guard let self, let textView = self.textView else { return }
                    guard self.isStillAt(cursorPos, in: path),
                          textView.string == content,
                          !self.autocompletePopup.isVisible else { return }

                    if let suggestion, !suggestion.text.isEmpty {
                        MainActor.assumeIsolated {
                            self.recordGhostTextDecisionIfPending(.superseded)
                        }
                        self.ghostText = suggestion.text
                        self.ghostTextInsertionLocation = cursorPos
                        self.ghostTextReplayHandle = suggestion.replayHandle
                        self.ghostTextShownAt = Date()
                        self.ghostTextSourceContent = content
                        self.renderGhostTextOverlay()
                    }
                }
            }
        }
    }

    @MainActor
    func recordGhostTextDecisionIfPending(_ decision: InlineCompletionReplayRecorder.Decision) {
        guard let handle = ghostTextReplayHandle else { return }
        let latencyMs: Double = ghostTextShownAt.map { Date().timeIntervalSince($0) * 1_000 } ?? 0
        InlineCompletionReplayRecorder.shared.recordDecision(
            handle,
            decision: decision,
            decisionLatencyMs: latencyMs,
            emitToTrustGraph: handle.emitToTrustGraph
        )
        ghostTextReplayHandle = nil
        ghostTextShownAt = nil
        if let projectRoot = ProjectStateManager.shared.projectRoot {
            InlineCompletionTrustGraphSyncer.shared.scheduleSync(projectRoot: projectRoot)
        }
    }

    func renderGhostTextOverlay() {
        guard let textView,
              let ghost = ghostText,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer else { return }

        ghostTextOverlay?.removeFromSuperview()
        let glyphRange = layoutManager.glyphRange(
            forCharacterRange: NSRange(location: ghostTextInsertionLocation, length: 0),
            actualCharacterRange: nil
        )
        let boundingRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        let origin = NSPoint(
            x: boundingRect.maxX + textView.textContainerOrigin.x,
            y: boundingRect.minY + textView.textContainerOrigin.y
        )

        let label = NSTextField(labelWithString: ghost)
        let italicFont = NSFont(
            descriptor: currentFont.fontDescriptor.withSymbolicTraits(.italic),
            size: currentFont.pointSize
        ) ?? currentFont
        label.font = italicFont
        label.textColor = NSColor.secondaryLabelColor.withAlphaComponent(0.45)
        label.backgroundColor = .clear
        label.isBordered = false
        label.isEditable = false
        label.isSelectable = false
        label.maximumNumberOfLines = 3
        label.lineBreakMode = .byClipping
        label.sizeToFit()

        let maxWidth = textView.visibleRect.maxX - origin.x - 20
        if label.frame.width > maxWidth {
            label.frame.size.width = max(0, maxWidth)
        }

        label.frame.origin = origin
        textView.addSubview(label)
        ghostTextOverlay = label
    }

    func clearGhostTextDisplay() {
        ghostTextOverlay?.removeFromSuperview()
        ghostTextOverlay = nil
    }

    func acceptGhostText(in textView: NSTextView) {
        guard let ghost = ghostText else { return }
        guard isGhostTextStillValid(in: textView) else {
            dismissGhostText(reason: .superseded)
            return
        }
        let insertRange = NSRange(location: ghostTextInsertionLocation, length: 0)
        if textView.shouldChangeText(in: insertRange, replacementString: ghost) {
            textView.replaceCharacters(in: insertRange, with: ghost)
            textView.didChangeText()
            MainActor.assumeIsolated {
                GhostTextTelemetry.shared.recordAcceptance()
                self.recordGhostTextDecisionIfPending(.accepted)
            }
        }
        dismissGhostText(reason: .accepted)
    }

    func dismissGhostText(reason: InlineCompletionReplayRecorder.Decision = .dismissed) {
        if reason != .accepted {
            MainActor.assumeIsolated {
                self.recordGhostTextDecisionIfPending(reason)
            }
        }
        ghostText = nil
        ghostTextInsertionLocation = 0
        ghostTextReplayHandle = nil
        ghostTextShownAt = nil
        ghostTextSourceContent = nil
        clearGhostTextDisplay()
    }

    func isGhostTextStillValid(in textView: NSTextView) -> Bool {
        guard ghostText != nil,
              textView.string == ghostTextSourceContent else { return false }
        let ranges = textView.burinSelectedRanges
        guard ranges.count == 1,
              let range = ranges.first,
              range.length == 0,
              range.location == ghostTextInsertionLocation else { return false }
        return true
    }
}
