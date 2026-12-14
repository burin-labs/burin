//
//  NativeCodeEditorView+TextCoordinator+Mouse.swift
//  burin
//
//  Mouse and hover handlers for the text-view coordinator: focus-viewport
//  recovery on window deactivation, scroll-to-line helpers, cmd-click goto
//  definition, column-select, plus the hover-tooltip and cmd-hover-underline
//  pipelines that drive the LSP definition preview.
//

import AppKit
import LSPClient
import SwiftUI

extension NativeCodeEditorView.Coordinator {
    func captureAndPreserveFocusViewport() {
        guard let scrollView else { return }
        focusTransitionOrigin = scrollView.contentView.bounds.origin
    }

    func restoreFocusViewportAfterDelay(
        count: Int,
        phase: Int = 0,
        includeAnimationFrame: Bool = false
    ) {
        guard count > phase,
              let focusOrigin = focusTransitionOrigin,
              let scrollView else { return }

        let delay = includeAnimationFrame ? TimeInterval(phase) * 0.05 : 0
        viewportRecoveryScheduler(delay) { [weak self] in
            guard let self,
                  let focusTransitionOrigin,
                  focusTransitionOrigin == focusOrigin,
                  self.scrollView === scrollView,
                  let textView = self.textView,
                  textView.window != nil
            else { return }

            let clampedOrigin = self.clampedScrollOrigin(focusOrigin, in: scrollView)
            scrollView.contentView.scroll(to: clampedOrigin)
            scrollView.reflectScrolledClipView(scrollView.contentView)
            scrollView.verticalScroller?.needsDisplay = true
            if phase + 1 < count {
                self.restoreFocusViewportAfterDelay(count: count, phase: phase + 1, includeAnimationFrame: includeAnimationFrame)
            } else {
                self.focusTransitionOrigin = nil
            }
        }
    }

    private func clampedScrollOrigin(_ origin: NSPoint, in scrollView: NSScrollView) -> NSPoint {
        let documentHeight = scrollView.documentView?.frame.height ?? 0
        let clipHeight = scrollView.contentView.bounds.height
        let maxOffsetY = max(0, documentHeight - clipHeight)
        return NSPoint(
            x: origin.x,
            y: min(max(0, origin.y), maxOffsetY)
        )
    }

    func scrollToLine(_ line: Int, in textView: NSTextView) {
        guard let lineRange = characterRange(forLine: line, in: textView) else { return }
        let caret = NSRange(location: lineRange.location, length: 0)
        textView.setSelectedRange(caret)
        textView.scrollRangeToVisible(caret)
    }

    func flashLine(_ line: Int, in textView: NSTextView) {
        // NativeEditorTextView owns full-row highlight painting so the
        // editor and gutter read as one continuous selected line.
        if let native = textView as? NativeEditorTextView {
            native.flashRowHighlight(line: line, color: .systemYellow)
            return
        }
        guard let layoutManager = textView.layoutManager,
              let lineRange = characterRange(forLine: line, in: textView)
        else { return }
        let flashColor = NSColor.systemYellow.withAlphaComponent(0.35)
        layoutManager.addTemporaryAttribute(.backgroundColor, value: flashColor, forCharacterRange: lineRange)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: lineRange)
        }
    }

    private func characterRange(forLine line: Int, in textView: NSTextView) -> NSRange? {
        let text = textView.string as NSString
        let starts = NativeEditorSelectionEngine.lineStarts(in: text)
        guard line >= 1, line <= starts.count else { return nil }
        return text.lineRange(for: NSRange(location: starts[line - 1], length: 0))
    }

    func currentLine(in textView: NSTextView) -> Int {
        let text = textView.string as NSString
        let location = textView.selectedRange().location
        var lineNumber = 1
        text.enumerateSubstrings(
            in: NSRange(location: 0, length: min(location, text.length)),
            options: [.byLines, .substringNotRequired]
        ) { _, _, _, _ in
            lineNumber += 1
        }
        return lineNumber
    }

    @MainActor
    func contextMenu(for textView: NSTextView, event: NSEvent) -> NSMenu? {
        guard let filePath else { return nil }
        let point = textView.convert(event.locationInWindow, from: nil)
        let charIndex = textView.characterIndexForInsertion(at: point)
        let pos = textView.lspPosition(at: charIndex)

        let selectedRange = textView.selectedRange()
        let selectedText: String
        if selectedRange.length > 0 {
            selectedText = (textView.string as NSString).substring(with: selectedRange)
        } else {
            selectedText = ""
        }

        let builder = EditorContextMenuBuilder(filePath: filePath) { [weak self] action in
            self?.editorActionHandler?(action)
        }
        return builder.buildMenu(line: pos.line, character: pos.character, selectedText: selectedText)
    }

    func handleMouseDown(_ event: NSEvent) -> NSEvent? {
        guard let textView,
              textView.window == event.window else {
            return event
        }

        cancelHoverTimer()
        HoverTooltipWindow.dismiss()

        let point = textView.convert(event.locationInWindow, from: nil)
        guard textView.bounds.contains(point) else { return event }
        let charIndex = textView.characterIndexForInsertion(at: point)

        if usesDefinitionHover(event.modifierFlags),
           let filePath,
           charIndex < (textView.string as NSString).length {
            let pos = textView.lspPosition(at: charIndex)
            editorActionHandler?(.gotoDefinition(path: filePath, line: pos.line, character: pos.character))
            return nil
        }

        if event.modifierFlags.contains(.option) {
            columnSelectionAnchor = charIndex
            optionMouseDownCaretLocation = charIndex
            optionMouseDownSelections = textView.burinSelectedRanges
            isColumnSelecting = false
            return nil
        }

        return event
    }

    func handleMouseDragged(_ event: NSEvent) -> NSEvent? {
        guard let textView,
              textView.window == event.window,
              let anchor = columnSelectionAnchor else {
            return event
        }
        let point = textView.convert(event.locationInWindow, from: nil)
        let target = textView.characterIndexForInsertion(at: point)
        guard target != anchor || isColumnSelecting else { return nil }
        isColumnSelecting = true
        let ranges = NativeEditorSelectionEngine.columnSelection(
            anchor: anchor,
            target: target,
            in: textView.string
        )
        textView.setBurinSelectedRanges(ranges)
        return nil
    }

    func handleMouseUp(_ event: NSEvent) -> NSEvent? {
        guard columnSelectionAnchor != nil else { return event }
        defer { clearOptionSelectionGesture() }
        guard !isColumnSelecting,
              let textView,
              textView.window == event.window,
              let caretLocation = optionMouseDownCaretLocation else {
            return nil
        }

        let ranges = NativeEditorSelectionEngine.togglingCaret(
            at: caretLocation,
            in: textView.string,
            selections: optionMouseDownSelections
        )
        textView.setBurinSelectedRanges(ranges)
        return nil
    }

    func usesDefinitionHover(_ flags: NSEvent.ModifierFlags) -> Bool {
        let relevant = flags.intersection([.command, .option, .shift, .control])
        return relevant == .command || relevant == [.command, .option]
    }

    private func clearOptionSelectionGesture() {
        columnSelectionAnchor = nil
        optionMouseDownCaretLocation = nil
        optionMouseDownSelections = []
        isColumnSelecting = false
    }

    func handleMouseMoved(_ event: NSEvent) -> NSEvent {
        if let window = textView?.window, !window.acceptsMouseMovedEvents {
            window.acceptsMouseMovedEvents = true
        }
        guard let textView else { return event }
        let eventScreenPoint = event.window.map { $0.convertPoint(toScreen: event.locationInWindow) }
        guard textView.window == event.window else {
            if let tooltipWindow = HoverTooltipWindow.current,
               event.window === tooltipWindow
                || eventScreenPoint.map({ tooltipWindow.containsScreenPoint($0, margin: 12) }) == true {
                cancelHoverTimer()
                clearCmdHoverUnderline()
                return event
            }
            clearCmdHoverUnderline()
            cancelHoverTimer()
            HoverTooltipWindow.dismiss()
            return event
        }

        let point = textView.convert(event.locationInWindow, from: nil)
        guard textView.bounds.contains(point) else {
            if let tooltipWindow = HoverTooltipWindow.current,
               eventScreenPoint.map({ tooltipWindow.containsScreenPoint($0, margin: 12) }) == true {
                cancelHoverTimer()
                clearCmdHoverUnderline()
                return event
            }
            clearCmdHoverUnderline()
            cancelHoverTimer()
            HoverTooltipWindow.dismiss()
            return event
        }

        if usesDefinitionHover(event.modifierFlags) {
            cancelHoverTimer()
            HoverTooltipWindow.dismiss()
            updateCmdHoverUnderline(at: point, in: textView)
            showCmdHoverTypeTooltip(at: point, in: textView)
        } else {
            clearCmdHoverUnderline()
            scheduleHoverTooltip(at: point, in: textView)
        }

        return event
    }

    private func updateCmdHoverUnderline(at point: NSPoint, in textView: NSTextView) {
        guard let layoutManager = textView.layoutManager else { return }

        let charIndex = textView.characterIndexForInsertion(at: point)
        let nsString = textView.string as NSString
        guard charIndex < nsString.length else {
            clearCmdHoverUnderline()
            return
        }

        let wordRange = nsString.rangeOfWord(at: charIndex)
        guard wordRange.length > 0 else {
            clearCmdHoverUnderline()
            return
        }

        if let themeColors,
           let color = layoutManager.temporaryAttribute(.foregroundColor, atCharacterIndex: charIndex, effectiveRange: nil) as? NSColor,
           colorsApproximatelyEqual(color, NSColor(themeColors.syntaxString))
            || colorsApproximatelyEqual(color, NSColor(themeColors.syntaxComment))
            || colorsApproximatelyEqual(color, NSColor(themeColors.syntaxNumber)) {
            clearCmdHoverUnderline()
            return
        }

        guard let filePath, !filePath.isEmpty else {
            clearCmdHoverUnderline()
            return
        }

        let pos = textView.lspPosition(at: charIndex)
        cmdHoverDefinitionTask?.cancel()
        cmdHoverDefinitionTask = Task { @MainActor in
            let locations = await LSPManager.shared.gotoDefinition(path: filePath, line: pos.line, character: pos.character)
            guard !Task.isCancelled else { return }
            if !locations.isEmpty {
                self.showCmdHoverUnderline(at: wordRange, in: layoutManager)
            } else {
                self.clearCmdHoverUnderline()
            }
        }
    }

    private func showCmdHoverUnderline(at wordRange: NSRange, in layoutManager: NSLayoutManager) {
        if let cmdHoverRange, cmdHoverRange == wordRange { return }
        clearCmdHoverUnderline()
        cmdHoverRange = wordRange
        layoutManager.addTemporaryAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, forCharacterRange: wordRange)
        layoutManager.addTemporaryAttribute(.underlineColor, value: NSColor.linkColor, forCharacterRange: wordRange)
        layoutManager.addTemporaryAttribute(.foregroundColor, value: NSColor.linkColor, forCharacterRange: wordRange)
        NSCursor.pointingHand.set()
    }

    func clearCmdHoverUnderline() {
        NSCursor.arrow.set()
        guard let cmdHoverRange,
              let layoutManager = textView?.layoutManager else {
            self.cmdHoverRange = nil
            return
        }

        layoutManager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: cmdHoverRange)
        layoutManager.removeTemporaryAttribute(.underlineColor, forCharacterRange: cmdHoverRange)
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: cmdHoverRange)
        self.cmdHoverRange = nil
        invalidateHighlighting()
        applyHighlighting()
    }

    private func colorsApproximatelyEqual(_ a: NSColor, _ b: NSColor) -> Bool {
        guard let ac = a.usingColorSpace(.deviceRGB),
              let bc = b.usingColorSpace(.deviceRGB) else { return false }
        let threshold: CGFloat = 0.05
        return abs(ac.redComponent - bc.redComponent) < threshold
            && abs(ac.greenComponent - bc.greenComponent) < threshold
            && abs(ac.blueComponent - bc.blueComponent) < threshold
    }

    private func scheduleHoverTooltip(at point: NSPoint, in textView: NSTextView) {
        let charIndex = textView.characterIndexForInsertion(at: point)
        let nsString = textView.string as NSString
        guard charIndex < nsString.length else {
            cancelHoverTimer()
            HoverTooltipWindow.dismiss()
            return
        }

        let wordRange = nsString.rangeOfWord(at: charIndex)
        guard wordRange.length > 0 else {
            cancelHoverTimer()
            HoverTooltipWindow.dismiss()
            return
        }

        if charIndex == lastHoverCharIndex { return }
        lastHoverCharIndex = charIndex

        cancelHoverTimer()
        // Keep the current tooltip while the pointer can still reach its
        // safe zone; handleMouseMoved owns final dismissal.

        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
            DispatchQueue.main.async {
                self?.showHoverTooltip(at: point, charIndex: charIndex, in: textView)
            }
        }
    }

    func cancelHoverTimer() {
        hoverTimer?.invalidate()
        hoverTimer = nil
        lastHoverCharIndex = -1
    }

    private func showHoverTooltip(at point: NSPoint, charIndex: Int, in textView: NSTextView) {
        guard hoverTimer != nil,
              let filePath else { return }

        let pos = textView.lspPosition(at: charIndex)
        Task { @MainActor in
            guard let result = await LSPManager.shared.hover(path: filePath, line: pos.line, character: pos.character),
                  let window = textView.window else { return }

            let viewPoint = textView.convert(point, to: nil)
            let screenPoint = window.convertPoint(toScreen: viewPoint)
            HoverTooltipWindow.show(markdown: result.contents, at: screenPoint, in: window, language: self.language)
        }
    }

    private func showCmdHoverTypeTooltip(at point: NSPoint, in textView: NSTextView) {
        let charIndex = textView.characterIndexForInsertion(at: point)
        guard charIndex < (textView.string as NSString).length,
              let filePath else { return }

        let pos = textView.lspPosition(at: charIndex)
        Task { @MainActor in
            guard let result = await LSPManager.shared.hover(path: filePath, line: pos.line, character: pos.character),
                  let window = textView.window else { return }

            let viewPoint = textView.convert(point, to: nil)
            let screenPoint = window.convertPoint(toScreen: viewPoint)
            HoverTooltipWindow.show(markdown: result.contents, at: screenPoint, in: window, language: self.language)
        }
    }
}
