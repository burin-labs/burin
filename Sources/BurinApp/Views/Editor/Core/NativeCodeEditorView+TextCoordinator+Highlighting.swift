//
//  NativeCodeEditorView+TextCoordinator+Highlighting.swift
//  burin
//
//  Syntax-coloring, diagnostic underlines, diff-line tints, and code-fold
//  rendering. Includes the NSLayoutManagerDelegate hooks that collapse
//  hidden fold ranges to zero-height line fragments.
//

import AppKit
import SwiftUI

extension NativeCodeEditorView.Coordinator {
    func invalidateHighlighting() {
        highlightGeneration &+= 1
        lastAppliedHighlightGeneration = -1
        lastHighlightedWorkRange = nil
    }

    func scheduleHighlighting() {
        scheduleHighlighting(delay: 0)
    }

    func scheduleHighlighting(delay: TimeInterval) {
        let token = UUID()
        highlightScheduleToken = token
        let work: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.highlightScheduleToken == token else { return }
            self.applyHighlighting()
        }

        if delay <= 0 {
            DispatchQueue.main.async(execute: work)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    /// Colors text that scrolling is about to show. Runs during the scroll, at
    /// most once per frame; a pending pass is never pushed back by more scrolling.
    func scheduleViewportHighlighting() {
        guard !isViewportHighlightScheduled else { return }
        isViewportHighlightScheduled = true
        let work: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.isViewportHighlightScheduled = false
            self.lastViewportHighlight = ProcessInfo.processInfo.systemUptime
            self.applyHighlighting()
        }
        let frame = 1 / Double(max(60, scrollView?.window?.screen?.maximumFramesPerSecond ?? 60))
        let wait = lastViewportHighlight + frame - ProcessInfo.processInfo.systemUptime
        if wait > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    func applyHighlighting() {
        let signpostState = EditorPerfSignposts.begin("ApplyHighlighting")
        defer { EditorPerfSignposts.end("ApplyHighlighting", signpostState) }
        guard !isHighlighting,
              let textView,
              let layoutManager = textView.layoutManager
        else { return }

        let textLength = textView.textStorage?.length ?? 0
        let everything = NSRange(location: 0, length: textLength)
        // The colored range is padded; compare what is on screen against it, or
        // every scrolled line would count as uncovered.
        let visibleRange = visibleCharacterRange(in: textView) ?? everything
        guard highlightGeneration != lastAppliedHighlightGeneration
                || !highlightedRangeCoversViewport(visibleRange)
        else { return }
        let workRange = Self.padded(visibleRange, by: 3000, textLength: textLength)
        let fullText = currentText
        lastAppliedHighlightGeneration = highlightGeneration
        lastHighlightedWorkRange = workRange

        isHighlighting = true
        defer { isHighlighting = false }

        clearMarks(layoutManager: layoutManager, range: workRange)
        let hiddenRanges = folds.map(\.hidden)
        let lineStarts = currentLineStarts
        applySyntaxColoring(
            fullText: fullText,
            workRange: workRange,
            hiddenRanges: hiddenRanges,
            layoutManager: layoutManager
        )
        applyDiagnosticUnderlines(
            workRange: workRange,
            lineStarts: lineStarts,
            hiddenRanges: hiddenRanges,
            layoutManager: layoutManager,
            fullText: fullText
        )
        applyDiffHighlights(workRange: workRange, hiddenRanges: hiddenRanges, layoutManager: layoutManager, fullText: fullText)
    }

    func applyFoldVisuals() {
        guard let documentView else { return layOutFolds() }
        documentView.keepingPlace {
            layOutFolds()
            return []
        }
    }

    /// At once, so that a scroll that follows finds the line (0-based) where it
    /// will be.
    func openFolds(hiding line: Int) {
        let hiding = folds.map(\.range).filter { $0.hiddenLines.contains(line) }.map(\.startLine)
        guard !hiding.isEmpty else { return }
        for start in hiding { gutterView?.onFoldToggle?(start) }
        foldedLines.subtract(hiding)
        applyFoldVisuals()
        lastAppliedFoldedLines = foldedLines
    }

    /// Folds stay with their blocks once `oldText` has become this editor's text.
    func moveFolds(from oldText: String, by changes: [TextReplacement]? = nil) {
        guard !shownFolds.isEmpty else { return }
        let changes = changes ?? TextMerge.replacements(from: oldText, to: currentText)
        shownFolds = shownFolds.compactMap { $0.moved(by: changes, from: oldText as NSString, to: currentText as NSString) }
        let moved = shownFolds.map(\.range)
        // The others are found again soon. Until then one can have the line of a moved one.
        foldRanges = moved + foldRanges.filter { !foldedLines.contains($0.startLine) }
        foldedLines = Set(moved.map(\.startLine))
        onFoldsMoved?(foldRanges, foldedLines)
    }

    /// New text has to be laid out with its folds, or without those that opened.
    func layOutFoldsOfNewText() {
        guard !foldedLines.isEmpty || !lastAppliedFoldedLines.isEmpty else { return }
        applyFoldVisuals()
        lastAppliedFoldedLines = foldedLines
    }

    var folds: [EditorPlace.Fold] {
        foldedLines.sorted().compactMap { startLine in
            guard let fold = foldRanges.first(where: { $0.startLine == startLine }) else { return nil }
            return hiddenCharacterRange(for: fold).map { EditorPlace.Fold(range: fold, hidden: $0) }
        }
    }

    /// For an editor whose text is not laid out yet and whose fold lines are
    /// those of `place`.
    func begin(at place: EditorPlace) {
        shownFolds = place.folds
        lastAppliedFoldedLines = Set(place.folds.map(\.range.startLine))
        documentView?.top = place.top
    }

    private func layOutFolds() {
        guard let textView,
              let textStorage = textView.textStorage,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer else { return }

        let nsString = textStorage.string as NSString
        guard nsString.length > 0 else { return }

        let fullRange = NSRange(location: 0, length: nsString.length)

        // Update cached hidden ranges — the layout manager delegate reads these
        // to zero line fragment heights and suppress glyph drawing.
        shownFolds = folds

        // Reset text attributes to visible defaults (highlighting will re-apply colors).
        isUpdatingFromTextView = true
        textStorage.beginEditing()
        textStorage.removeAttribute(.paragraphStyle, range: fullRange)
        textStorage.addAttribute(.font, value: currentFont, range: fullRange)
        textStorage.addAttribute(.foregroundColor, value: defaultTextColor, range: fullRange)
        textStorage.endEditing()
        isUpdatingFromTextView = false

        // Invalidate layout — the delegate will:
        //   1. Zero line fragment heights during layout (shouldSetLineFragmentRect)
        //   2. Mark hidden glyphs as notShown after layout (didCompleteLayoutFor)
        // Order matters: notShown must be set AFTER layout, because invalidateLayout
        // regenerates glyphs and wipes any previously set notShown flags.
        layoutManager.invalidateLayout(forCharacterRange: fullRange, actualCharacterRange: nil)
        layoutManager.ensureLayout(for: textContainer)

        invalidateHighlighting()
        DispatchQueue.main.async { [weak self] in
            self?.documentView?.syncLayoutToViewport()
            self?.applyHighlighting()
            self?.gutterView?.needsDisplay = true
        }
    }

    // MARK: - NSLayoutManagerDelegate (code folding)

    // swiftlint:disable:next function_parameter_count
    func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<NSRect>,
        lineFragmentUsedRect: UnsafeMutablePointer<NSRect>,
        baselineOffset: UnsafeMutablePointer<CGFloat>,
        in textContainer: NSTextContainer,
        forGlyphRange glyphRange: NSRange
    ) -> Bool {
        guard !cachedHiddenRanges.isEmpty else { return false }

        let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)

        for hiddenRange in cachedHiddenRanges {
            if charRange.location >= hiddenRange.location
                && NSMaxRange(charRange) <= NSMaxRange(hiddenRange) {
                // This line fragment is entirely within a collapsed fold — zero it out.
                lineFragmentRect.pointee.size.height = 0
                lineFragmentUsedRect.pointee.size.height = 0
                baselineOffset.pointee = 0
                return true
            }
        }

        return false
    }

    func layoutManager(
        _ layoutManager: NSLayoutManager,
        didCompleteLayoutFor textContainer: NSTextContainer?,
        atEnd layoutFinishedFlag: Bool
    ) {
        // After layout completes, mark hidden fold glyphs as notShown to prevent
        // drawing. This MUST happen after layout because invalidateLayout regenerates
        // glyphs and clears any previously set notShown flags.
        guard !cachedHiddenRanges.isEmpty else { return }

        for hiddenRange in cachedHiddenRanges {
            let glyphRange = layoutManager.glyphRange(
                forCharacterRange: hiddenRange, actualCharacterRange: nil
            )
            guard glyphRange.length > 0 else { continue }
            for i in glyphRange.location..<NSMaxRange(glyphRange) {
                layoutManager.setNotShownAttribute(true, forGlyphAt: i)
            }
        }
    }

    func visibleCharacterRange(in textView: NSTextView) -> NSRange? {
        guard let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer,
              let scrollView = textView.enclosingScrollView else { return nil }

        let visibleRect = scrollView.contentView.bounds
        let glyphRange = layoutManager.glyphRange(forBoundingRect: visibleRect, in: textContainer)
        return layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
    }

    private static func padded(_ range: NSRange, by padding: Int, textLength: Int) -> NSRange {
        let start = max(0, range.location - padding)
        let end = min(textLength, NSMaxRange(range) + padding)
        return NSRange(location: start, length: max(0, end - start))
    }

    func highlightedRangeCoversViewport(_ viewportRange: NSRange) -> Bool {
        guard let lastHighlightedWorkRange else { return false }
        return NSLocationInRange(viewportRange.location, lastHighlightedWorkRange)
            && NSMaxRange(viewportRange) <= NSMaxRange(lastHighlightedWorkRange)
    }

    private func hiddenCharacterRange(for fold: FoldRange) -> NSRange? {
        let starts = currentLineStarts
        let lines = fold.hiddenLines
        guard !lines.isEmpty, lines.lowerBound < starts.count else { return nil }
        let start = starts[lines.lowerBound]
        // With the last line break, so that no empty row is left.
        let end = lines.upperBound < starts.count ? starts[lines.upperBound] : textView?.textStorage?.length ?? 0
        return start < end ? NSRange(location: start, length: end - start) : nil
    }

    /// The lines collapsed folds hide in the current layout.
    var foldedLineRanges: FoldedLineRanges {
        guard !cachedHiddenRanges.isEmpty else { return FoldedLineRanges([]) }
        return FoldedLineRanges(cachedHiddenRanges.map {
            lineIndex.lineCount(startingBefore: $0.location)..<lineIndex.lineCount(startingBefore: NSMaxRange($0))
        })
    }

    func hiddenFoldBodyLines() -> Set<Int> { Set(folds.flatMap(\.range.hiddenLines)) }

    private func clearMarks(layoutManager: NSLayoutManager, range: NSRange) {
        layoutManager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: range)
        layoutManager.removeTemporaryAttribute(.underlineColor, forCharacterRange: range)
        layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range)
        layoutManager.removeTemporaryAttribute(.toolTip, forCharacterRange: range)
    }

    /// Colors only the work range, so a keystroke in a large file costs about
    /// the same as one in a small file. While the new colors take too long the
    /// old ones stay, which move with their text.
    private func applySyntaxColoring(
        fullText: String,
        workRange: NSRange,
        hiddenRanges: [NSRange],
        layoutManager: NSLayoutManager
    ) {
        guard syntaxUpdates != nil, let colors = themeColors,
              let spans = syntax.spans(for: fullText, language: language, in: workRange, viewer: self) else { return }
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: workRange)
        for span in spans where !intersectsHiddenFold(span.range, hiddenRanges: hiddenRanges) {
            layoutManager.addTemporaryAttribute(
                .foregroundColor,
                value: span.token.color(in: colors),
                forCharacterRange: span.range
            )
        }
    }

    private func applyDiagnosticUnderlines(
        workRange: NSRange,
        lineStarts: [Int],
        hiddenRanges: [NSRange],
        layoutManager: NSLayoutManager,
        fullText: String
    ) {
        guard !diagnostics.isEmpty else { return }
        let nsText = fullText as NSString
        let workEnd = workRange.location + workRange.length

        for diagnostic in diagnostics {
            guard diagnostic.line < lineStarts.count else { continue }
            let lineStart = lineStarts[diagnostic.line]
            let lineEnd = diagnostic.line + 1 < lineStarts.count ? lineStarts[diagnostic.line + 1] - 1 : nsText.length
            if lineEnd < workRange.location || lineStart > workEnd { continue }

            let lineLength = lineEnd - lineStart
            let startChar = min(diagnostic.startCharacter, lineLength)
            let endChar = min(diagnostic.endCharacter, lineLength)
            guard endChar > startChar else { continue }

            let range = NSRange(location: lineStart + startChar, length: endChar - startChar)
            guard NSMaxRange(range) <= nsText.length,
                  !intersectsHiddenFold(range, hiddenRanges: hiddenRanges) else { continue }

            let style = NSUnderlineStyle.thick.rawValue | NSUnderlineStyle.patternDot.rawValue
            layoutManager.addTemporaryAttribute(.underlineStyle, value: style, forCharacterRange: range)
            layoutManager.addTemporaryAttribute(.underlineColor, value: diagnostic.severity.color.withAlphaComponent(0.95), forCharacterRange: range)
            layoutManager.addTemporaryAttribute(.toolTip, value: diagnostic.message, forCharacterRange: range)
        }
    }

    private func applyDiffHighlights(
        workRange: NSRange,
        hiddenRanges: [NSRange],
        layoutManager: NSLayoutManager,
        fullText: String
    ) {
        guard !diffHighlightLines.isEmpty else { return }

        let nsString = fullText as NSString
        let addedBackground = BurinColors.AppKit.diffAdded
        let deletedBackground = BurinColors.AppKit.diffRemoved
        let workEnd = workRange.location + workRange.length
        var charIndex = 0
        var lineNumber = 1

        while charIndex < nsString.length {
            let lineRange = nsString.lineRange(for: NSRange(location: charIndex, length: 0))
            if NSMaxRange(lineRange) >= workRange.location && charIndex <= workEnd {
                if intersectsHiddenFold(lineRange, hiddenRanges: hiddenRanges) {
                    charIndex = NSMaxRange(lineRange)
                    lineNumber += 1
                    if charIndex > workEnd { break }
                    continue
                }
                switch diffHighlightLines[lineNumber] {
                case .added:
                    layoutManager.addTemporaryAttribute(.backgroundColor, value: addedBackground, forCharacterRange: lineRange)
                case .deleted:
                    layoutManager.addTemporaryAttribute(.backgroundColor, value: deletedBackground, forCharacterRange: lineRange)
                case .none:
                    break
                }
            }

            charIndex = NSMaxRange(lineRange)
            lineNumber += 1
            if charIndex > workEnd { break }
        }
    }

    private func intersectsHiddenFold(_ range: NSRange, hiddenRanges: [NSRange]) -> Bool {
        hiddenRanges.contains { NSIntersectionRange($0, range).length > 0 }
    }
}
