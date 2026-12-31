//
//  NativeCodeEditorView.swift
//  burin
//
//  In-house native editor core. The long-term goal is to replace the brittle
//  SwiftUI gutter + NSTextView bridge with a fully native editor island while
//  preserving NSScrollView as the representable root so the outer SwiftUI shell
//  remains stable.
//

import SwiftUI
import AppKit
import LSPClient

private func themeSignature(_ colors: ThemeColors?) -> String {
    colors.map(String.init(describing:)) ?? "nil"
}

private func diagnosticsSignature(_ diagnostics: [DiagnosticEntry]) -> Int {
    var hasher = Hasher()
    hasher.combine(diagnostics.count)
    for diagnostic in diagnostics {
        hasher.combine(diagnostic.filePath)
        hasher.combine(diagnostic.line)
        hasher.combine(diagnostic.startCharacter)
        hasher.combine(diagnostic.endCharacter)
        hasher.combine(diagnostic.message)
        hasher.combine(diagnostic.severity.rawValue)
        hasher.combine(diagnostic.source)
    }
    return hasher.finalize()
}

struct NativeCodeEditorView: NSViewRepresentable {
    @Binding var text: String
    var font: NSFont
    var textColor: NSColor
    var backgroundColor: NSColor
    var language: String
    var themeColors: ThemeColors?
    var filePath: String?
    var diagnostics: [DiagnosticEntry]
    var gitGutterInfo: GitGutterInfo?
    var foldRanges: [FoldRange]
    var foldedLines: Set<Int>
    var showBlame: Bool = false
    var blameLines: [BlameLine] = []
    var enableGhostText: Bool = false
    var diffHighlightLines: [Int: DiffLineHighlight] = [:]
    var testLines: [Int: TestItem] = [:]
    var breakpointLines: Set<Int> = []
    var verifiedBreakpointLines: Set<Int> = []
    var currentExecutionLine: Int?
    var allowsBreakpointInteraction: Bool = true
    var breakpointSuppressionReason: String?
    var onFoldToggle: ((Int) -> Void)?
    var onRunTest: ((TestItem) -> Void)?
    var onBreakpointToggle: ((Int) -> Void)?
    var onBreakpointCommand: ((Int) -> Void)?
    var onEditorAction: ((EditorAction) -> Void)?
    var gutterData: GutterData
    /// The document's highlighter, shared with its minimap so one parse tree
    /// serves both.
    var highlighter = MultiLanguageHighlighter()
    /// Line starts of the open text. The coordinator maintains it; the views
    /// around the editor read it.
    var lineIndex = EditorLineIndex()

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, gutterData: gutterData, highlighter: highlighter, lineIndex: lineIndex)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        CGSize(
            width: proposal.width ?? nsView.frame.width,
            height: proposal.height ?? nsView.frame.height
        )
    }

    // swiftlint:disable:next function_body_length
    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        // Shows behind an always-visible scroll bar, whose track is nearly clear.
        scrollView.drawsBackground = true
        scrollView.backgroundColor = backgroundColor
        scrollView.borderType = .noBorder
        let clipView = NSClipView(frame: scrollView.bounds)
        clipView.postsBoundsChangedNotifications = true
        scrollView.contentView = clipView
        scrollView.postsFrameChangedNotifications = true
        scrollView.setAccessibilityIdentifier("burin.editor.scrollView")
        if let filePath {
            scrollView.identifier = NSUserInterfaceItemIdentifier(filePath)
        }

        let textView = NativeEditorTextView(usingTextLayoutManager: false)
        textView.editorCoordinator = context.coordinator
        textView.delegate = context.coordinator
        textView.font = font
        textView.textColor = textColor
        textView.backgroundColor = backgroundColor
        textView.drawsBackground = true
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.usesFindPanel = true
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        // Writing Tools is a prose feature; rewriting/proofreading source code is
        // a non-goal (#1465). It would otherwise default on for editable text.
        if #available(macOS 15.2, *) {
            textView.writingToolsBehavior = .none
        }
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = []
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.heightTracksTextView = false
        textView.textContainer?.lineFragmentPadding = 0
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.layoutManager?.delegate = context.coordinator
        textView.string = text
        // Setting the text leaves the caret after its last character.
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.setAccessibilityLabel(editorAccessibilityLabel)
        textView.setAccessibilityHelp(String(localized: "Edit source code. Multi-cursor selections are announced as they change."))

        let gutterView = GutterView(textView: textView, scrollView: scrollView)
        gutterView.lineNumberColor = .secondaryLabelColor
        gutterView.currentLineColor = textColor

        let documentView = NativeEditorDocumentView(
            scrollView: scrollView,
            textView: textView,
            gutterView: gutterView
        )
        documentView.backgroundColor = backgroundColor
        scrollView.documentView = documentView

        context.coordinator.textView = textView
        context.coordinator.scrollView = scrollView
        context.coordinator.documentView = documentView
        context.coordinator.gutterView = gutterView
        context.coordinator.filePath = filePath
        context.coordinator.language = language
        context.coordinator.themeColors = themeColors
        context.coordinator.currentFont = font
        context.coordinator.defaultTextColor = textColor
        context.coordinator.detectFileIndentation(text)
        context.coordinator.diagnostics = diagnostics
        context.coordinator.diffHighlightLines = diffHighlightLines
        context.coordinator.editorActionHandler = onEditorAction
        context.coordinator.breakpointCommandHandler = onBreakpointCommand
        context.coordinator.enableGhostText = enableGhostText
        context.coordinator.applyGutterState(GutterStateParams(
            diagnostics: diagnostics,
            gitGutterInfo: gitGutterInfo,
            foldRanges: foldRanges,
            foldedLines: foldedLines,
            showBlame: showBlame,
            blameLines: blameLines,
            diffHighlightLines: diffHighlightLines,
            testLines: testLines,
            breakpointLines: breakpointLines,
            verifiedBreakpointLines: verifiedBreakpointLines,
            currentExecutionLine: currentExecutionLine,
            allowsBreakpointInteraction: allowsBreakpointInteraction,
            breakpointSuppressionReason: breakpointSuppressionReason,
            onFoldToggle: onFoldToggle,
            onRunTest: onRunTest,
            onBreakpointToggle: onBreakpointToggle
        ))
        context.coordinator.installObservers()
        context.coordinator.setupEventMonitors()

        DispatchQueue.main.async {
            documentView.syncLayoutToViewport()
            context.coordinator.applyHighlighting()
            gutterView.needsDisplay = true
        }

        return scrollView
    }

    // swiftlint:disable:next function_body_length
    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = context.coordinator.textView,
              let documentView = context.coordinator.documentView
        else { return }

        let didLanguageChange = context.coordinator.language != language
        let didThemeChange = themeSignature(context.coordinator.themeColors) != themeSignature(themeColors)
        let didFontChange = context.coordinator.currentFont.fontName != font.fontName
            || context.coordinator.currentFont.pointSize != font.pointSize
        let didDiagnosticsChange = diagnosticsSignature(context.coordinator.diagnostics) != diagnosticsSignature(diagnostics)
        let didDiffHighlightsChange = context.coordinator.diffHighlightLines != diffHighlightLines
        let didTextColorChange = context.coordinator.defaultTextColor != textColor

        context.coordinator.filePath = filePath
        context.coordinator.language = language
        context.coordinator.themeColors = themeColors
        context.coordinator.currentFont = font
        context.coordinator.defaultTextColor = textColor
        context.coordinator.detectFileIndentation(text)
        context.coordinator.diagnostics = diagnostics
        context.coordinator.diffHighlightLines = diffHighlightLines
        context.coordinator.editorActionHandler = onEditorAction
        context.coordinator.breakpointCommandHandler = onBreakpointCommand
        context.coordinator.enableGhostText = enableGhostText

        // Each of these restyles the whole document, even when nothing changed.
        if didFontChange { textView.font = font }
        if didTextColorChange { textView.textColor = textColor }
        textView.backgroundColor = backgroundColor
        textView.insertionPointColor = textColor
        textView.typingAttributes = [
            .font: font,
            .foregroundColor: textColor
        ]
        textView.setAccessibilityLabel(editorAccessibilityLabel)
        textView.setAccessibilityHelp(String(localized: "Edit source code. Multi-cursor selections are announced as they change."))
        documentView.backgroundColor = backgroundColor
        scrollView.backgroundColor = backgroundColor

        if didLanguageChange || didThemeChange || didFontChange || didDiagnosticsChange || didDiffHighlightsChange {
            context.coordinator.invalidateHighlighting()
        }

        context.coordinator.applyGutterState(GutterStateParams(
            diagnostics: diagnostics,
            gitGutterInfo: gitGutterInfo,
            foldRanges: foldRanges,
            foldedLines: foldedLines,
            showBlame: showBlame,
            blameLines: blameLines,
            diffHighlightLines: diffHighlightLines,
            testLines: testLines,
            breakpointLines: breakpointLines,
            verifiedBreakpointLines: verifiedBreakpointLines,
            currentExecutionLine: currentExecutionLine,
            allowsBreakpointInteraction: allowsBreakpointInteraction,
            breakpointSuppressionReason: breakpointSuppressionReason,
            onFoldToggle: onFoldToggle,
            onRunTest: onRunTest,
            onBreakpointToggle: onBreakpointToggle
        ))

        if foldedLines != context.coordinator.lastAppliedFoldedLines {
            context.coordinator.applyFoldVisuals()
            context.coordinator.lastAppliedFoldedLines = foldedLines
        }

        let didModelTextChange = !context.coordinator.isUpdatingFromTextView && context.coordinator.currentText != text
        if didModelTextChange {
            let selectedRanges = textView.burinSelectedRanges
            textView.string = text
            let textLength = (textView.string as NSString).length
            let clampedSelections = selectedRanges.map { range -> NSRange in
                let safeLocation = min(range.location, textLength)
                let safeLength = min(range.length, max(0, textLength - safeLocation))
                return NSRange(location: safeLocation, length: safeLength)
            }
            textView.setBurinSelectedRanges(clampedSelections)
            context.coordinator.invalidateHighlighting()

            if !foldedLines.isEmpty {
                context.coordinator.applyFoldVisuals()
                context.coordinator.lastAppliedFoldedLines = foldedLines
            }
        }

        if scrollView.identifier?.rawValue != filePath {
            scrollView.identifier = filePath.map { NSUserInterfaceItemIdentifier(rawValue: $0) }
        }

        let needsViewportSync = didModelTextChange || didFontChange
        let needsHighlightRefresh = didModelTextChange
            || didLanguageChange
            || didThemeChange
            || didFontChange
            || didDiagnosticsChange
            || didDiffHighlightsChange

        guard needsViewportSync || needsHighlightRefresh else { return }

        DispatchQueue.main.async {
            if needsViewportSync {
                documentView.syncLayoutToViewport()
            }
            if needsHighlightRefresh {
                context.coordinator.applyHighlighting()
            }
            context.coordinator.gutterView?.needsDisplay = true
        }
    }

    private var editorAccessibilityLabel: String {
        var pieces = ["Code editor"]
        if let filePath {
            pieces.append(URL(fileURLWithPath: filePath).lastPathComponent)
        }
        let trimmedLanguage = language.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLanguage.isEmpty {
            pieces.append(trimmedLanguage)
        }
        return pieces.joined(separator: ", ")
    }

    // Coordinator is defined in NativeCodeEditorView+TextCoordinator.swift
}

final class NativeEditorTextView: NSTextView {
    weak var editorCoordinator: NativeCodeEditorView.Coordinator?
    /// 1-based line number to paint a full-row highlight on (debugger
    /// execution position). `nil` means no highlight.
    var executionHighlightLine: Int?
    /// 1-based line + transient color for short-lived row highlights
    /// (jump-to-definition pulse, search match flash). The renderer
    /// automatically clears this after `transientHighlightTTL` seconds.
    var transientHighlight: (line: Int, color: NSColor)?
    /// Seconds to keep `transientHighlight` visible before fading out.
    let transientHighlightTTL: TimeInterval = 0.45
    // Injectable scheduler seams (overridden in tests to run synchronously).
    // `work` is @MainActor so call sites can do main-actor work directly; the
    // default impls bridge to GCD via a synchronous assumeIsolated hop on the
    // main queue. The closure types are @MainActor so the synchronous test
    // overrides ({ _, work in work() }) stay on the main actor too.
    var responderTransitionScheduler: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            MainActor.assumeIsolated { work() }
        }
    }
    var responderTransitionAsyncScheduler: @MainActor (@escaping @MainActor () -> Void) -> Void = { work in
        DispatchQueue.main.async {
            MainActor.assumeIsolated { work() }
        }
    }
    private var isRestoringResponderState = false
    /// Set while the document view sizes this view. AppKit answers a new width
    /// by scrolling to the caret, which lays out every line above it and moves
    /// the reader away from what is on screen.
    var isSizingToViewport = false
    private var focusTransitionVersion: UInt = 0
    private var additionalInsertionPointRects: [NSRect] = []
    private var lastAccessibilitySelectionSummary: String?
    override var isFlipped: Bool { true }

    override func becomeFirstResponder() -> Bool {
        var didChangeResponder = false
        preserveVisibleOriginForResponderTransition {
            didChangeResponder = super.becomeFirstResponder()
        }
        return didChangeResponder
    }

    override func resignFirstResponder() -> Bool {
        var didChangeResponder = false
        preserveVisibleOriginForResponderTransition {
            didChangeResponder = super.resignFirstResponder()
        }
        return didChangeResponder
    }

    /// The click that focuses the editor also places the caret, so the
    /// selection saved when focus arrived must not come back over it.
    override func mouseDown(with event: NSEvent) {
        advanceResponderTransition(restoring: false)
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        advanceResponderTransition(restoring: false)
        if editorCoordinator?.handleKeyDown(event, in: self) == true {
            return
        }
        super.keyDown(with: event)
    }

    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        advanceResponderTransition(restoring: false)
        if editorCoordinator?.insertText(insertString, replacementRange: replacementRange, in: self) == true {
            return
        }
        super.insertText(insertString, replacementRange: replacementRange)
    }

    override func paste(_ sender: Any?) {
        advanceResponderTransition(restoring: false)
        if editorCoordinator?.pasteAtSelections(in: self) == true {
            return
        }
        super.paste(sender)
    }

    override func deleteBackward(_ sender: Any?) {
        if editorCoordinator?.deleteSelections(direction: .backward, in: self) == true {
            return
        }
        super.deleteBackward(sender)
    }

    override func deleteForward(_ sender: Any?) {
        if editorCoordinator?.deleteSelections(direction: .forward, in: self) == true {
            return
        }
        super.deleteForward(sender)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        editorCoordinator?.contextMenu(for: self, event: event) ?? super.menu(for: event)
    }

    override func scrollRangeToVisible(_ range: NSRange) {
        guard !isRestoringResponderState, !isSizingToViewport else { return }
        super.scrollRangeToVisible(range)
    }

    /// Paint full-row highlight bands behind the glyph layer. Called once
    /// per draw cycle by NSTextView before glyphs/selection. Keeping the
    /// band painted here (rather than via attribute string background)
    /// ensures it stretches the full text container width — matching the
    /// gutter's same-line yellow band so the row reads as a single bar.
    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        if let line = executionHighlightLine,
           let band = lineRowRect(for: line) {
            NSColor.systemYellow.withAlphaComponent(0.10).setFill()
            band.fill()
        }
        if let pulse = transientHighlight,
           let band = lineRowRect(for: pulse.line) {
            pulse.color.withAlphaComponent(0.18).setFill()
            band.fill()
        }
    }

    override func drawInsertionPoint(in rect: NSRect, color: NSColor, turnedOn flag: Bool) {
        super.drawInsertionPoint(in: rect, color: color, turnedOn: flag)
        guard flag else {
            for rect in additionalInsertionPointRects {
                setNeedsDisplay(rect.insetBy(dx: -2, dy: -2))
            }
            additionalInsertionPointRects = []
            return
        }

        let primary = selectedRange()
        let extraCaretRanges = burinSelectedRanges
            .filter { $0.length == 0 && $0 != primary }
            .prefix(NativeEditorSelectionEngine.maximumSelectionCount)
        guard !extraCaretRanges.isEmpty else { return }

        color.setFill()
        additionalInsertionPointRects = extraCaretRanges.compactMap { caretRange in
            guard let caretRect = insertionPointRect(for: caretRange) else { return nil }
            caretRect.fill()
            return caretRect
        }
    }

    private func insertionPointRect(for range: NSRange) -> NSRect? {
        guard let window else { return nil }
        var actualRange = NSRange(location: 0, length: 0)
        let screenRect = firstRect(forCharacterRange: range, actualRange: &actualRange)
        guard !screenRect.isEmpty else { return nil }
        let windowRect = window.convertFromScreen(screenRect)
        var localRect = convert(windowRect, from: nil)
        localRect.size.width = max(1.5, localRect.size.width)
        return localRect
    }

    /// Compute the full-row rect for a 1-based line number, in text-view
    /// coordinates. Spans `bounds.width` so the band reaches the right
    /// edge regardless of line content length.
    private func lineRowRect(for line: Int) -> NSRect? {
        guard line > 0,
              let layoutManager = layoutManager,
              let textContainer = textContainer else { return nil }
        let nsString = self.string as NSString
        // Walk lines to find the character range for this 1-based line.
        var current = 1
        var idx = 0
        while idx < nsString.length {
            let lineRange = nsString.lineRange(for: NSRange(location: idx, length: 0))
            if current == line {
                let glyphRange = layoutManager.glyphRange(forCharacterRange: lineRange,
                                                          actualCharacterRange: nil)
                let rect = layoutManager.boundingRect(forGlyphRange: glyphRange,
                                                      in: textContainer)
                return NSRect(
                    x: 0,
                    y: rect.origin.y + textContainerOrigin.y,
                    width: bounds.width,
                    height: rect.height
                )
            }
            idx = NSMaxRange(lineRange)
            current += 1
        }
        return nil
    }

    /// Flash a transient row highlight (jump-to-def pulse / search-match
    /// flash). Auto-clears after `transientHighlightTTL` seconds.
    func flashRowHighlight(line: Int, color: NSColor = .systemBlue) {
        transientHighlight = (line, color)
        needsDisplay = true
        DispatchQueue.main.asyncAfter(deadline: .now() + transientHighlightTTL) { [weak self] in
            guard let self else { return }
            if self.transientHighlight?.line == line {
                self.transientHighlight = nil
                self.needsDisplay = true
            }
        }
    }

    func preserveVisibleOriginForResponderTransition(_ body: () -> Void) {
        guard let scrollView = enclosingScrollView else {
            body()
            return
        }

        let preservedOrigin = scrollView.contentView.bounds.origin
        let preservedSelection = clampedSelectionRanges()
        let transitionVersion = advanceResponderTransition(restoring: true)

        body()
        restoreVisibleOrigin(preservedOrigin, in: scrollView)
        restoreSelection(preservedSelection)
        responderTransitionAsyncScheduler { [weak self, weak scrollView] in
            guard let self, let scrollView else { return }
            guard self.focusTransitionVersion == transitionVersion else { return }
            self.restoreVisibleOrigin(preservedOrigin, in: scrollView)
            self.restoreSelection(preservedSelection)
            self.responderTransitionScheduler(0.18) { [weak self] in
                guard let self else { return }
                guard self.focusTransitionVersion == transitionVersion else { return }
                self.isRestoringResponderState = false
            }
        }
    }

    @discardableResult
    private func advanceResponderTransition(restoring: Bool) -> UInt {
        focusTransitionVersion &+= 1
        isRestoringResponderState = restoring
        return focusTransitionVersion
    }

    private func clampedSelectionRanges() -> [NSRange] {
        let contentLength = string.utf16.count
        guard contentLength > 0 else { return [NSRange(location: 0, length: 0)] }

        return burinSelectedRanges.map { currentSelection in
            let safeLocation = min(max(0, currentSelection.location), contentLength)
            let safeLength = min(max(0, currentSelection.length), max(0, contentLength - safeLocation))
            return NSRange(location: safeLocation, length: safeLength)
        }
    }

    private func restoreSelection(_ ranges: [NSRange]) {
        let length = string.utf16.count
        let clamped = ranges.map { range in
            let safeLocation = min(max(0, range.location), length)
            let safeLength = min(max(0, range.length), max(0, length - safeLocation))
            return NSRange(location: safeLocation, length: safeLength)
        }
        setBurinSelectedRanges(clamped)
    }

    private func restoreVisibleOrigin(_ origin: NSPoint, in scrollView: NSScrollView) {
        guard let documentView = scrollView.documentView else { return }

        let clipHeight = scrollView.contentView.bounds.height
        let maxOffsetY = max(0, documentView.frame.height - clipHeight)
        let clampedOrigin = NSPoint(
            x: scrollView.contentView.bounds.origin.x,
            y: min(max(0, origin.y), maxOffsetY)
        )
        scrollView.contentView.scroll(to: clampedOrigin)
        synchronizeScrollViewState(scrollView)
    }

    private func synchronizeScrollViewState(_ scrollView: NSScrollView) {
        scrollView.reflectScrolledClipView(scrollView.contentView)
        scrollView.verticalScroller?.needsDisplay = true
        scrollView.horizontalScroller?.needsDisplay = true
        scrollView.needsDisplay = true
    }

    func updateMultiSelectionAccessibility(_ selections: [NSRange]) {
        let summary = NativeEditorSelectionEngine.accessibilitySummary(in: string, selections: selections)
        setAccessibilityHelp(summary)
        guard summary != lastAccessibilitySelectionSummary else { return }
        lastAccessibilitySelectionSummary = summary

        guard let summary else { return }
        NSAccessibility.post(
            element: self,
            notification: .announcementRequested,
            userInfo: [
                .announcement: summary,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ]
        )
    }
}

final class NativeEditorDocumentView: NSView {
    weak var scrollView: NSScrollView?
    let textView: NativeEditorTextView
    let gutterView: GutterView
    var backgroundColor: NSColor = .textBackgroundColor
    let minimumTextWidth: CGFloat = 240
    private var lastResolvedTextWidth: CGFloat = 0
    private var lastMeasuredContentHeight: CGFloat = 0
    private var isFillingLayout = false

    init(scrollView: NSScrollView, textView: NativeEditorTextView, gutterView: GutterView) {
        self.scrollView = scrollView
        self.textView = textView
        self.gutterView = gutterView
        super.init(frame: .zero)

        addSubview(gutterView)
        addSubview(textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        backgroundColor.setFill()
        dirtyRect.fill()
    }

    func syncLayoutToViewport(focusRecovery: Bool = false) {
        let signpostState = EditorPerfSignposts.begin("SyncLayoutToViewport")
        defer { EditorPerfSignposts.end("SyncLayoutToViewport", signpostState) }
        guard let scrollView else { return }
        textView.isSizingToViewport = true
        defer { textView.isSizingToViewport = false }

        let clipBounds = scrollView.contentView.bounds
        let gutterWidth = gutterView.gutterWidth
        let requestedTextWidth = clipBounds.width - gutterWidth
        let availableTextWidth = resolveTextWidth(requestedTextWidth)
        let provisionalHeight = max(textView.frame.height, clipBounds.height)
        let topLine = abs(textView.frame.width - availableTextWidth) > 0.5 ? topVisibleLine() : nil

        // Resolve the text width before TextKit lays out wrapped lines so
        // transient activation geometry cannot desync document height and scroll chrome.
        textView.frame = NSRect(
            x: gutterWidth,
            y: 0,
            width: availableTextWidth,
            height: provisionalHeight
        )

        textView.textContainer?.containerSize = NSSize(
            width: availableTextWidth - (textView.textContainerInset.width * 2),
            height: .greatestFiniteMagnitude
        )
        textView.textContainer?.widthTracksTextView = true
        let measuredContentHeight = measuredTextContentHeight()
        let contentHeight = sanitizedContentHeight(
            measuredContentHeight,
            textWidth: availableTextWidth,
            focusRecovery: focusRecovery
        )
        let viewHeight = max(contentHeight, clipBounds.height)

        frame = NSRect(x: 0, y: 0, width: gutterWidth + availableTextWidth, height: viewHeight)
        gutterView.frame = NSRect(x: 0, y: 0, width: gutterWidth, height: viewHeight)
        textView.frame = NSRect(x: gutterWidth, y: 0, width: availableTextWidth, height: viewHeight)

        if let topLine { keepAtTop(topLine) }
        synchronizeScrollViewChrome()
        clampScrollOffsetToDocumentBounds()
        fillLayout()
    }

    // MARK: - Laying out text that is not on screen

    /// A new width or new text leaves the whole document without layout. Only
    /// what is on screen is laid out at once; the rest follows here in short
    /// slices, because one pass over 50,000 lines blocks for about 300 ms.
    /// Until it is done TextKit guesses where later lines are; as the guesses
    /// are corrected, AppKit moves the scroll position to match.
    private func fillLayout() {
        guard !isFillingLayout, hasTextWithoutLayout else { return }
        isFillingLayout = true
        scheduleLayoutSlice()
    }

    private func scheduleLayoutSlice() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.004) { [weak self] in
            self?.layOutSlice()
        }
    }

    private func layOutSlice() {
        guard let layoutManager = textView.layoutManager else { return }
        textView.isSizingToViewport = true
        defer { textView.isSizingToViewport = false }

        let deadline = ProcessInfo.processInfo.systemUptime + 0.003
        var isAdvancing = true
        while isAdvancing, hasTextWithoutLayout, ProcessInfo.processInfo.systemUptime < deadline {
            let first = layoutManager.firstUnlaidCharacterIndex()
            let count = min(4000, textLength - first)
            layoutManager.ensureLayout(forCharacterRange: NSRange(location: first, length: count))
            isAdvancing = layoutManager.firstUnlaidCharacterIndex() > first
        }

        if isAdvancing, hasTextWithoutLayout {
            scheduleLayoutSlice()
        } else {
            isFillingLayout = false
            applyContentHeight(measuredTextContentHeight())
        }
    }

    private var textLength: Int { textView.textStorage?.length ?? 0 }

    private var hasTextWithoutLayout: Bool {
        guard let layoutManager = textView.layoutManager else { return false }
        return layoutManager.firstUnlaidCharacterIndex() < textLength
    }

    private func applyContentHeight(_ contentHeight: CGFloat) {
        guard let scrollView else { return }
        lastMeasuredContentHeight = contentHeight
        let height = max(contentHeight, scrollView.contentView.bounds.height)
        frame.size.height = height
        gutterView.frame.size.height = height
        textView.frame.size.height = height
        synchronizeScrollViewChrome()
        clampScrollOffsetToDocumentBounds()
        gutterView.needsDisplay = true
    }

    /// The first line on screen and how far it is scrolled past the top edge.
    private func topVisibleLine() -> (character: Int, offset: CGFloat)? {
        guard let scrollView,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer,
              textLength > 0
        else { return nil }
        let top = scrollView.contentView.bounds.origin.y
        guard top > 0 else { return nil }
        let inset = textView.textContainerInset.height
        let glyph = layoutManager.glyphIndex(for: NSPoint(x: 0, y: top - inset), in: textContainer)
        let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return (layoutManager.characterIndexForGlyph(at: glyph), top - inset - line.minY)
    }

    private func keepAtTop(_ line: (character: Int, offset: CGFloat)) {
        guard let scrollView, let layoutManager = textView.layoutManager, line.character < textLength else { return }
        layoutManager.ensureLayout(forCharacterRange: NSRange(location: line.character, length: 1))
        let glyph = layoutManager.glyphIndexForCharacter(at: line.character)
        let rect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let origin = scrollView.contentView.bounds.origin
        let top = rect.minY + textView.textContainerInset.height + line.offset
        guard abs(top - origin.y) > 0.5 else { return }
        scrollView.contentView.scroll(to: NSPoint(x: origin.x, y: top))
    }

    private func resolveTextWidth(_ requestedTextWidth: CGFloat) -> CGFloat {
        if requestedTextWidth > 0 {
            let resolvedTextWidth = max(minimumTextWidth, requestedTextWidth)
            lastResolvedTextWidth = resolvedTextWidth
            return resolvedTextWidth
        }

        guard lastResolvedTextWidth > 0 else {
            return minimumTextWidth
        }
        return lastResolvedTextWidth
    }

    private func sanitizedContentHeight(
        _ measuredContentHeight: CGFloat,
        textWidth: CGFloat,
        focusRecovery: Bool
    ) -> CGFloat {
        guard focusRecovery,
              lastMeasuredContentHeight > 0,
              abs(textWidth - lastResolvedTextWidth) <= 1
        else {
            lastMeasuredContentHeight = measuredContentHeight
            return measuredContentHeight
        }

        // Focus-recovery relayouts are not content changes. TextKit can report
        // transient height growth for the same buffer during responder churn;
        // keep height monotonic here so scroll bounds stay tied to real content.
        let isTransientHeightSpike = measuredContentHeight > (lastMeasuredContentHeight * 1.85)
        guard !isTransientHeightSpike else {
            return lastMeasuredContentHeight
        }

        if measuredContentHeight > lastMeasuredContentHeight {
            return lastMeasuredContentHeight
        }

        lastMeasuredContentHeight = measuredContentHeight
        return measuredContentHeight
    }

    func clampScrollOffsetToDocumentBounds() {
        guard let scrollView else { return }

        let clipBounds = scrollView.contentView.bounds
        let maxOffsetY = max(0, frame.height - clipBounds.height)
        let clampedY = min(max(0, clipBounds.origin.y), maxOffsetY)
        guard abs(clampedY - clipBounds.origin.y) > 0.5 else { return }

        let clampedOrigin = NSPoint(x: clipBounds.origin.x, y: clampedY)
        scrollView.contentView.scroll(to: clampedOrigin)
        synchronizeScrollViewChrome()
    }

    func synchronizeScrollViewChrome() {
        guard let scrollView else { return }
        scrollView.reflectScrolledClipView(scrollView.contentView)
        scrollView.verticalScroller?.needsDisplay = true
        scrollView.horizontalScroller?.needsDisplay = true
        scrollView.needsDisplay = true
    }

    private func measuredTextContentHeight() -> CGFloat {
        guard let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer
        else {
            return 400
        }

        let nsText = textView.string as NSString
        guard nsText.length > 0 else {
            let lineHeight = textView.font?.ascender.magnitude ?? 14
            return ceil(lineHeight + (textView.textContainerInset.height * 2) + 8)
        }

        let tailRange = nsText.lineRange(for: NSRange(location: max(0, nsText.length - 1), length: 0))
        layoutManager.ensureLayout(forCharacterRange: tailRange)

        let tailGlyphRange = layoutManager.glyphRange(forCharacterRange: tailRange, actualCharacterRange: nil)
        let tailRect = layoutManager.boundingRect(forGlyphRange: tailGlyphRange, in: textContainer)
        let lineHeight = layoutManager.defaultLineHeight(for: textView.font ?? .monospacedSystemFont(ofSize: 12, weight: .regular))
        let extraBottom = layoutManager.extraLineFragmentTextContainer === textContainer
            ? layoutManager.extraLineFragmentRect.maxY
            : 0
        var contentBottom = tailRect.maxY
        if textView.string.hasSuffix("\n"),
           layoutManager.extraLineFragmentTextContainer === textContainer {
            let extraLineBottom = min(
                extraBottom,
                tailRect.maxY + lineHeight
            )
            contentBottom = max(contentBottom, extraLineBottom)
        }
        if hasTextWithoutLayout, textView.editorCoordinator?.cachedHiddenRanges.isEmpty == true,
           let lines = textView.editorCoordinator?.currentLineStarts.count {
            // TextKit's guess can be a third of the real height, which would
            // stop scrolling there. No line is shorter than this.
            contentBottom = max(contentBottom, CGFloat(lines) * lineHeight)
        }
        return ceil(contentBottom + textView.textContainerInset.height + 8)
    }
}
