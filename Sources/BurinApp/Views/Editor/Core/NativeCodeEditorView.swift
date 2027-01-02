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
    /// The open file, if this editor shows one. It then gets every edit, and
    /// `text` is only read.
    var document: DocumentModel?
    /// Nil where an editor has no place of its own to come back to.
    var pane: EditorPane?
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
    var onFoldsMoved: (([FoldRange], Set<Int>) -> Void)?
    var onRunTest: ((TestItem) -> Void)?
    var onBreakpointToggle: ((Int) -> Void)?
    var onBreakpointCommand: ((Int) -> Void)?
    var onEditorAction: ((EditorAction) -> Void)?
    /// Whether this is the editor its window last used, which takes its commands.
    var isFocusedPane = true
    var onFocus: (() -> Void)?
    var gutterData: GutterData
    /// Set for the pane that files open in.
    var selection: SelectedFile?
    /// The document's syntax colors, shared with its other panes and its minimap.
    var syntax = DocumentSyntax()
    /// Line starts of the open text. The coordinator maintains it; the views
    /// around the editor read it.
    var lineIndex = EditorLineIndex()

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(text: $text, gutterData: gutterData, syntax: syntax, lineIndex: lineIndex)
        // By the time the view is on screen a small file is parsed.
        syntax.prepare(text, language: language, viewer: coordinator)
        return coordinator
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
        let place = pane.flatMap { document?.places.place(in: $0, for: text) }
        textView.setBurinSelectedRanges(place?.selections ?? [NSRange(location: 0, length: 0)])
        textView.setAccessibilityLabel(editorAccessibilityLabel)
        textView.setAccessibilityHelp(String(localized: "Edit source code. Multi-cursor selections are announced as they change."))

        let gutterView = GutterView(textView: textView, scrollView: scrollView)
        gutterView.lineNumberColor = .secondaryLabelColor
        gutterView.currentLineColor = textColor
        gutterView.zoom = font.pointSize / BurinFontSize.code

        let documentView = NativeEditorDocumentView(
            scrollView: scrollView,
            textView: textView,
            gutterView: gutterView
        )
        documentView.backgroundColor = backgroundColor
        scrollView.documentView = documentView

        context.coordinator.textView = textView
        context.coordinator.documentText = text
        context.coordinator.document = document
        context.coordinator.pane = pane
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
        context.coordinator.onFoldsMoved = onFoldsMoved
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
        context.coordinator.selection = selection
        updateUse(in: context)
        context.coordinator.installObservers()
        context.coordinator.setupEventMonitors()
        // Before the first layout, which then has to be done only once.
        if let place { context.coordinator.begin(at: place) }
        if let pane { document?.places.didOpen(textView, in: pane) }

        DispatchQueue.main.async {
            documentView.syncLayoutToViewport()
            context.coordinator.applyHighlighting()
            gutterView.needsDisplay = true
        }

        return scrollView
    }

    /// An editor is in use once its pane is, also before anyone clicks in it.
    private func updateUse(in context: Context) {
        let coordinator = context.coordinator
        coordinator.codeDestination = context.environment.codeDestination
        coordinator.onFocus = onFocus
        if isFocusedPane, !coordinator.isFocusedPane, let textView = coordinator.textView {
            coordinator.codeDestination?.use(textView)
        }
        coordinator.isFocusedPane = isFocusedPane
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

        updateUse(in: context)
        context.coordinator.filePath = filePath
        context.coordinator.language = language
        context.coordinator.themeColors = themeColors
        context.coordinator.currentFont = font
        context.coordinator.defaultTextColor = textColor
        context.coordinator.detectFileIndentation(text)
        context.coordinator.diagnostics = diagnostics
        context.coordinator.diffHighlightLines = diffHighlightLines
        context.coordinator.editorActionHandler = onEditorAction
        context.coordinator.onFoldsMoved = onFoldsMoved
        context.coordinator.breakpointCommandHandler = onBreakpointCommand
        context.coordinator.enableGhostText = enableGhostText

        // Each of these restyles the whole document, even when nothing changed.
        if didFontChange {
            documentView.keepingPlace {
                textView.font = font
                documentView.gutterView.zoom = font.pointSize / BurinFontSize.code
                return []
            }
        }
        if didTextColorChange {
            textView.textColor = textColor
            context.coordinator.gutterView?.currentLineColor = textColor
        }
        textView.backgroundColor = backgroundColor
        textView.insertionPointColor = textColor
        if didTextColorChange { textView.updateInsertionPointStateAndRestartTimer(false) }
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

        context.coordinator.selection = selection
        context.coordinator.document = document
        context.coordinator.takeDocumentText(document?.content ?? text)

        if scrollView.identifier?.rawValue != filePath {
            scrollView.identifier = filePath.map { NSUserInterfaceItemIdentifier(rawValue: $0) }
        }

        let needsViewportSync = didFontChange
        let needsHighlightRefresh = didLanguageChange
            || didThemeChange
            || didFontChange
            || didDiagnosticsChange
            || didDiffHighlightsChange

        guard needsViewportSync || needsHighlightRefresh else { return }

        DispatchQueue.main.async {
            if needsViewportSync {
                // Not inside `keepingPlace` above: there it loses the reader's place.
                documentView.syncLayoutToViewport()
            }
            if needsHighlightRefresh {
                context.coordinator.applyHighlighting()
            }
            context.coordinator.gutterView?.needsDisplay = true
        }
    }

    /// Every way of closing or changing a file ends here. The coordinator is
    /// gone by the time the text view leaves the window.
    static func dismantleNSView(_: NSScrollView, coordinator: Coordinator) {
        coordinator.closeFloatingViews()
        coordinator.stopColoring()
        guard let textView = coordinator.textView else { return }
        coordinator.codeDestination?.remove(textView)
        if let pane = coordinator.pane { coordinator.document?.places.willClose(textView, in: pane) }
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
    fileprivate var isRestoringResponderState = false
    /// Set while the document view sizes this view. AppKit answers a new width
    /// by scrolling to the caret, which lays out every line above it and moves
    /// the reader away from what is on screen.
    var isSizingToViewport = false
    private var focusTransitionVersion: UInt = 0
    private var lastAccessibilitySelectionSummary: String?
    override var isFlipped: Bool { true }

    override func becomeFirstResponder() -> Bool {
        var didChangeResponder = false
        preserveVisibleOriginForResponderTransition {
            didChangeResponder = super.becomeFirstResponder()
        }
        if didChangeResponder {
            editorCoordinator?.wasFocused()
            editorCoordinator?.postCaret(hasMoved: false)
        }
        return didChangeResponder
    }

    override func resignFirstResponder() -> Bool {
        var didChangeResponder = false
        preserveVisibleOriginForResponderTransition {
            didChangeResponder = super.resignFirstResponder()
        }
        if didChangeResponder { editorCoordinator?.closeFloatingViews() }
        return didChangeResponder
    }

    var place: EditorPlace? {
        guard let coordinator = editorCoordinator else { return nil }
        return EditorPlace(
            text: coordinator.documentText,
            selections: burinSelectedRanges,
            top: coordinator.documentView?.top,
            folds: coordinator.folds
        )
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        editorCoordinator?.codeDestination?.refresh()
        // Not now: SwiftUI is still putting the window together.
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in self?.editorCoordinator?.postCaret(hasMoved: false) }
        editorCoordinator?.takeKeyboardSoon()
    }

    func takeKeyboard() {
        guard let window, window.firstResponder !== self, window.makeFirstResponder(self) else { return }
        // A jump that follows must be able to scroll.
        advanceResponderTransition(restoring: false)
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

    /// AppKit would do these at the first caret and leave the others looking in use.
    override func doCommand(by selector: Selector) {
        let everywhere = [#selector(insertNewline(_:)), #selector(insertTab(_:)), #selector(deleteBackward(_:)), #selector(deleteForward(_:))]
        if !everywhere.contains(selector) { editorCoordinator?.collapseExtraSelections(in: self) }
        super.doCommand(by: selector)
    }

    override func insertNewline(_ sender: Any?) {
        if editorCoordinator?.insertNewline(in: self) == true { return }
        super.insertNewline(sender)
    }

    override func insertTab(_ sender: Any?) {
        if editorCoordinator?.insertTab(in: self) == true { return }
        super.insertTab(sender)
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

    /// Steps belong to the document, not to one of its editors. AppKit would
    /// record its own in any manager it finds here, so `undoManager` is nil and
    /// the commands are answered directly. Text without a document, as in a
    /// notebook cell, uses its window's history.
    private var history: UndoManager? { editorCoordinator?.document?.undoManager ?? undoManager }

    @objc func undo(_ sender: Any?) { goThroughHistory { $0.undo() } }
    @objc func redo(_ sender: Any?) { goThroughHistory { $0.redo() } }

    private func goThroughHistory(_ move: (UndoManager) -> Void) {
        guard let history else { return }
        editorCoordinator?.isGoingThroughHistory = true
        move(history)
        editorCoordinator?.isGoingThroughHistory = false
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(undo(_:)):
            menuItem.title = history?.undoMenuItemTitle ?? menuItem.title
            return history?.canUndo ?? false
        case #selector(redo(_:)):
            menuItem.title = history?.redoMenuItemTitle ?? menuItem.title
            return history?.canRedo ?? false
        default: return super.validateMenuItem(menuItem)
        }
    }

    /// Also when an input method gives up what it was composing, which AppKit
    /// does not report as a change of text.
    override func unmarkText() {
        // AppKit also calls this on ordinary keys.
        let wasComposing = hasMarkedText()
        super.unmarkText()
        if wasComposing { editorCoordinator?.catchUpSoon() }
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        // An input method composes in one place only.
        editorCoordinator?.collapseExtraSelections(in: self)
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        if !hasMarkedText() { editorCoordinator?.catchUpSoon() }
    }

    // MARK: - Several carets

    /// Every selection, when one of several is empty. AppKit would forget it.
    var selectionsWithCarets: [NSRange]?
    /// Set while `setBurinSelectedRanges` runs. Any other new selection, such as
    /// a click's or an arrow key's, leaves one caret.
    private var nextSelectionsWithCarets: [NSRange]?
    /// AppKit shows the first caret itself.
    private(set) var extraCarets: [NSTextInsertionIndicator] = []

    func select(_ ranges: [NSRange]) {
        nextSelectionsWithCarets = ranges.count > 1 && ranges.contains { $0.length == 0 } ? ranges : nil
        setSelectedRanges(ranges.map(NSValue.init(range:)), affinity: .downstream, stillSelecting: false)
        nextSelectionsWithCarets = nil
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        let hadCarets = selectionsWithCarets != nil
        selectionsWithCarets = nextSelectionsWithCarets
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        if hadCarets || selectionsWithCarets != nil { updateInsertionPointStateAndRestartTimer(true) }
    }

    /// AppKit calls this whenever its own caret moves, hides or starts to blink.
    override func updateInsertionPointStateAndRestartTimer(_ restart: Bool) {
        super.updateInsertionPointStateAndRestartTimer(restart)
        guard selectionsWithCarets != nil || !extraCarets.isEmpty else { return }
        let places = (selectionsWithCarets ?? []).filter { $0.length == 0 && $0 != selectedRange() }
        while extraCarets.count > places.count { extraCarets.removeLast().removeFromSuperview() }
        while extraCarets.count < places.count {
            extraCarets.append(NSTextInsertionIndicator())
            addSubview(extraCarets[extraCarets.count - 1])
        }
        let isShown = window?.isKeyWindow == true && window?.firstResponder === self
        for (caret, place) in zip(extraCarets, places) {
            if let rect = caretRect(at: place.location) { caret.frame = rect }
            caret.color = insertionPointColor
            if restart || !isShown { caret.displayMode = .hidden }
            if isShown { caret.displayMode = .automatic }
        }
    }

    /// Also for text that is off screen, where AppKit gives no place.
    private func caretRect(at location: Int) -> NSRect? {
        guard let layoutManager, let length = textStorage?.length, length > 0 else { return nil }
        var rect = layoutManager.extraLineFragmentRect
        if location < length || rect.height == 0 {
            let character = min(location, length - 1)
            let glyph = layoutManager.glyphIndexForCharacter(at: character)
            rect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            rect.origin.x += layoutManager.location(forGlyphAt: glyph).x
            if location == length { rect.origin.x = layoutManager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil).maxX }
        }
        return NSRect(x: rect.minX + textContainerOrigin.x, y: rect.minY + textContainerOrigin.y, width: 0, height: rect.height)
    }

    override func scrollRangeToVisible(_ range: NSRange) {
        guard !isRestoringResponderState, !isSizingToViewport else { return }
        guard let documentView = superview as? NativeEditorDocumentView else {
            return super.scrollRangeToVisible(range)
        }
        documentView.scrollToText { super.scrollRangeToVisible(range) }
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
        if (documentView as? NativeEditorDocumentView)?.returnToHeldLine() == true { return }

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
    /// Until this is false again the document's height is partly a guess.
    private(set) var isFillingLayout = false
    /// When something other than a layout slice last kept the main thread busy.
    private var lastOtherWork: TimeInterval = 0
    private var isPlacingText = false
    /// The line at the top of the view, kept there while layout is unfinished.
    /// Nil at the very top of the document.
    private var heldLine: HeldLine?
    private var lastJump: TimeInterval = 0

    private struct HeldLine {
        var character: Int
        /// How far the line is scrolled past the top edge.
        var offset: CGFloat
        /// Where the line was in the text when it was last put in place, or nil
        /// when an edit above has moved it since.
        var position: CGFloat?
    }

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
        // New geometry moves the scroll position before the text has followed.
        let wasPlacingText = isPlacingText
        isPlacingText = true
        let wasLaidOut = !hasTextWithoutLayout

        let clipBounds = scrollView.contentView.bounds
        let gutterWidth = gutterView.gutterWidth
        let requestedTextWidth = clipBounds.width - gutterWidth
        let availableTextWidth = resolveTextWidth(requestedTextWidth)
        let provisionalHeight = max(textView.frame.height, clipBounds.height)
        let isNewWidth = abs(textView.frame.width - availableTextWidth) > 0.5
        // AppKit shrinks the view to its text otherwise, and a click below a
        // short text misses it.
        textView.minSize.height = clipBounds.height
        if isNewWidth, wasLaidOut { heldLine = topVisibleLine() }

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

        if isNewWidth { putHeldLineAtTop() }
        if !textView.extraCarets.isEmpty { textView.updateInsertionPointStateAndRestartTimer(false) }
        synchronizeScrollViewChrome()
        clampScrollOffsetToDocumentBounds()
        isPlacingText = wasPlacingText
        if !isNewWidth { showTextAtScrollPosition() }
        fillLayout()
    }

    // MARK: - Laying out text that is not on screen

    /// A new width or new text leaves the whole document without layout. Only
    /// what is on screen is laid out at once; the rest follows here in short
    /// slices, because one pass over 50,000 lines blocks for about 300 ms.
    /// Until it is done TextKit guesses where later lines are; each slice
    /// corrects some guesses and puts the held line back at the top.
    private func fillLayout() {
        guard !isFillingLayout, hasTextWithoutLayout else { return }
        isFillingLayout = true
        scheduleLayoutSlice()
    }

    /// Slices follow each other at once only while nothing else wants the main
    /// thread. Otherwise they stay short and leave time between them, for a
    /// frame that is due, wherever in the app it is.
    private func scheduleLayoutSlice() {
        let sliceEnd = ProcessInfo.processInfo.systemUptime
        // Anything else that was waiting, such as drawing, runs before this.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if now - sliceEnd > 0.001 { self.lastOtherWork = now }
            // No timer otherwise: macOS can hold one back for a tenth of a second
            // or more in an app that is not in front.
            guard self.isMainThreadShared else { return self.layOutSlice() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.004) { [weak self] in self?.layOutSlice() }
        }
    }

    private var isMainThreadShared: Bool {
        hasRecentInput || ProcessInfo.processInfo.systemUptime - lastOtherWork < 0.3
    }

    /// Whether someone typed, scrolled or moved the mouse here a moment ago.
    private var hasRecentInput: Bool {
        guard let event = NSApp.currentEvent else { return false }
        return ProcessInfo.processInfo.systemUptime - event.timestamp < 0.3
    }

    private func layOutSlice() {
        let signpostState = EditorPerfSignposts.begin("LayOutSlice")
        defer { EditorPerfSignposts.end("LayOutSlice", signpostState) }
        guard hasTextWithoutLayout else {
            isFillingLayout = false
            return useFinishedLayout()
        }
        var isAdvancing = false
        placeText {
            isAdvancing = layOutText(within: isMainThreadShared ? 0.003 : 0.006)
            putHeldLineAtTop()
        }
        if isAdvancing, hasTextWithoutLayout {
            scheduleLayoutSlice()
        } else {
            isFillingLayout = false
            applyContentHeight(measuredTextContentHeight())
            heldLine = nil
        }
    }

    /// TextKit, or a scroll, can lay out the last of the text before a slice
    /// does. The reader may have moved on, so the held line is not put back, but
    /// the end of the file stays on screen when its height turns out larger.
    private func useFinishedLayout() {
        heldLine = nil
        guard let clipView = scrollView?.contentView else { return }
        let isAtEnd = clipView.bounds.minY > 0 && clipView.bounds.maxY >= frame.height - 1
        placeText {
            applyContentHeight(measuredTextContentHeight())
            if isAtEnd {
                clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: max(0, frame.height - clipView.bounds.height)))
                synchronizeScrollViewChrome()
            }
        }
    }

    /// What is at the top of the view, as an `EditorPlace` keeps it. Setting it
    /// works only before the text is laid out.
    var top: (character: Int, offset: CGFloat)? {
        get { (hasTextWithoutLayout ? heldLine : topVisibleLine()).map { ($0.character, $0.offset) } }
        set { heldLine = newValue.map { HeldLine(character: $0.character, offset: $0.offset, position: nil) } }
    }

    /// Keeps the held line on the same text when an edit moves that text.
    func textDidChange(in editedRange: NSRange, changeInLength delta: Int) {
        guard let character = heldLine?.character, editedRange.location <= character else { return }
        let isBelowEdit = character >= NSMaxRange(editedRange) - delta
        heldLine?.character = isBelowEdit ? character + delta : editedRange.location
        heldLine?.position = nil
    }

    /// Runs a change that moves the lines on screen, such as new text, a new
    /// font or a fold, and puts the same line back at the top of the view. The
    /// change returns the text it replaced, first to last and by its old place,
    /// which can move that line.
    func keepingPlace(_ change: () -> [TextReplacement]) {
        guard let coordinator = textView.editorCoordinator else { return _ = change() }
        let top = hasTextWithoutLayout ? heldLine : topVisibleLine()
        let line = top.map { coordinator.lineIndex.line(at: $0.character) }
        let oldStarts = coordinator.currentLineStarts
        let column = top.flatMap { top in line.map { top.character - oldStarts[$0] } }
        placeText {
            let replaced = change()
            guard let top, var line, var column, textLength > 0 else { return heldLine = nil }
            var offset = top.offset
            let starts = coordinator.currentLineStarts
            @MainActor func newLine(at character: Int) -> Int {
                coordinator.lineIndex.line(at: character)
            }
            func moved(_ character: Int) -> Int {
                replaced.reversed().reduce(NSRange(location: character, length: 0)) { $0.moved(by: $1) }.location
            }
            // Text above grew or shrank. Inside replaced text no line is the
            // same one, so there the line number has to do, counted from where
            // that text now starts.
            if let around = replaced.first(where: { $0.range.location <= top.character && top.character < NSMaxRange($0.range) }) {
                let oldFirstLine = oldStarts.count { $0 <= around.range.location } - 1
                line += newLine(at: moved(around.range.location)) - oldFirstLine
            } else if !replaced.isEmpty {
                line = newLine(at: moved(top.character))
                column = moved(top.character) - starts[line]
            } else if let start = coordinator.foldedLineRanges.start(ofFoldHiding: line) {
                (line, column, offset) = (start, 0, 0)
            }
            let start = starts[min(line, starts.count - 1)]
            let end = line + 1 < starts.count ? starts[line + 1] : textLength
            let character = min(start + column, max(start, end - 1), textLength - 1)
            heldLine = HeldLine(character: character, offset: offset, position: nil)
            putHeldLineAtTop()
            // Nothing is left to move it, and a later edit must not bring it back.
            if !hasTextWithoutLayout { heldLine = nil }
        }
    }

    /// Runs `body` with AppKit's own scrolling held off. While it corrects its
    /// guesses TextKit scrolls to where it thinks the visible text went.
    private func placeText(_ body: () -> Void) {
        let wasPlacingText = isPlacingText
        let wasSizing = textView.isSizingToViewport
        isPlacingText = true
        textView.isSizingToViewport = true
        body()
        textView.isSizingToViewport = wasSizing
        isPlacingText = wasPlacingText
    }

    /// Extends the laid-out text from its end until `isDone` or time runs out.
    /// Returns false when TextKit stops making progress.
    @discardableResult
    private func layOutText(within seconds: TimeInterval, until isDone: () -> Bool = { false }) -> Bool {
        guard let layoutManager = textView.layoutManager else { return false }
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while hasTextWithoutLayout, !isDone(), ProcessInfo.processInfo.systemUptime < deadline {
            let first = layoutManager.firstUnlaidCharacterIndex()
            let count = min(4000, textLength - first)
            layoutManager.ensureLayout(forCharacterRange: NSRange(location: first, length: count))
            guard layoutManager.firstUnlaidCharacterIndex() > first else { return false }
        }
        return true
    }

    /// Runs a scroll aimed at a character rather than a position: TextKit
    /// brings the right text on screen wherever it thinks that text is.
    func scrollToText(_ scroll: () -> Void) {
        // While the storage is still reporting an edit this is TextKit following
        // its guess of where the text went, not a request to show something. The
        // held line goes back once the edit is done.
        if hasTextWithoutLayout, textView.textStorage?.editedMask.isEmpty == false { return }
        let wasPlacingText = isPlacingText
        isPlacingText = true
        scroll()
        isPlacingText = wasPlacingText
        if hasTextWithoutLayout {
            closeGapBelowText()
            heldLine = topVisibleLine()
        }
    }

    /// Laying out the screen can show that the text ends higher than TextKit
    /// guessed when it scrolled there.
    private func closeGapBelowText() {
        guard let clipView = scrollView?.contentView else { return }
        placeText {
            for _ in 0..<Self.maxCorrections {
                layOutVisibleText()
                let textEnd = ceil(textBottom() + textView.textContainerInset.height + 8)
                let lowest = max(0, textEnd - clipView.bounds.height)
                guard clipView.bounds.origin.y > lowest else { return }
                clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: lowest))
            }
        }
    }

    /// Puts the held line back after something else moved the view. Returns
    /// false when layout is finished and a saved position can be used instead.
    func returnToHeldLine() -> Bool {
        guard hasTextWithoutLayout else { return false }
        placeText { putHeldLineAtTop() }
        return true
    }

    /// How long a jump may lay out text to reach its final place. One jump gets
    /// about a frame and a half, enough for roughly 4,000 lines; the steps of a
    /// scroll bar drag follow each other and get a fraction of a frame.
    var longestJump: TimeInterval = 0.025
    /// Each correction lays out more of the screen, so two or three are enough.
    private static let maxCorrections = 6

    private func jumpBudget() -> TimeInterval {
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastJump = now }
        return now - lastJump < 0.25 ? 0.002 : longestJump
    }

    /// Puts real text on screen after the view was scrolled to a position whose
    /// text has no layout yet. The document already has its full height, but
    /// TextKit still guesses that the text ends well above that.
    func showTextAtScrollPosition() {
        if isFillingLayout, !hasTextWithoutLayout, !isPlacingText { return useFinishedLayout() }
        guard !isPlacingText, !textView.isRestoringResponderState, hasTextWithoutLayout,
              let scrollView, let coordinator = textView.editorCoordinator
        else { return }
        var isNear = false
        var isInPlace = false
        placeText {
            let origin = scrollView.contentView.bounds.origin.y
            let position = heldLinePosition
            isNear = isHeldLineNearScreen
            if let heldLine {
                // Either an edit moved the line, or nothing scrolled, or TextKit
                // found out where the text on screen really is and scrolled
                // after it, to the nearest row.
                let expected = (heldLine.position ?? 0) + heldLine.offset + textView.textContainerInset.height
                isInPlace = heldLine.position == nil
                    || isNear && (position != heldLine.position || abs(origin - expected) < 0.5)
            }
            if isInPlace { putHeldLineAtTop() }
        }
        if isInPlace { return }
        if !isNear {
            let clipView = scrollView.contentView
            let origin = clipView.bounds.origin
            let isAtEnd = clipView.bounds.maxY >= frame.height - 1
            let line = lineWithoutLayout(at: clipView.bounds.maxY, coordinator: coordinator)
            placeText {
                layOutText(within: jumpBudget()) { !isAtEnd && laidOutBottom >= clipView.bounds.maxY }
                growToFitText(coordinator)
                if !isAtEnd, laidOutBottom >= clipView.bounds.maxY || !hasTextWithoutLayout {
                    clipView.scroll(to: origin)
                } else {
                    putAtBottom(line: line, coordinator: coordinator)
                }
            }
            scrollView.reflectScrolledClipView(clipView)
        }
        placeText { layOutVisibleText() }
        heldLine = topVisibleLine()
    }

    /// The line a position past the laid-out text stands for. Wrapping there is
    /// not known yet, so the remaining lines share the remaining height evenly.
    private func lineWithoutLayout(at position: CGFloat, coordinator: NativeCodeEditorView.Coordinator) -> Int {
        guard let layoutManager = textView.layoutManager else { return 0 }
        let folds = coordinator.foldedLineRanges
        let lineCount = coordinator.currentLineStarts.count
        let firstRow = folds.row(ofLine: coordinator.lineIndex.lineCount(startingBefore: layoutManager.firstUnlaidCharacterIndex()))
        let rowCount = folds.row(ofLine: lineCount) - firstRow
        let top = laidOutBottom
        let fraction = min(1, max(0, (position - top) / max(1, frame.height - top)))
        return min(lineCount - 1, folds.line(atRow: firstRow + Int(CGFloat(rowCount) * fraction)))
    }

    private func putAtBottom(line: Int, coordinator: NativeCodeEditorView.Coordinator) {
        guard let scrollView, let layoutManager = textView.layoutManager, textLength > 0 else { return }
        let starts = coordinator.currentLineStarts
        let end = line + 1 < starts.count ? starts[line + 1] : textLength
        let last = max(0, end - 1)
        let clipView = scrollView.contentView
        // Laying out the screen above the line can move the line itself.
        for _ in 0..<Self.maxCorrections {
            layoutManager.ensureLayout(forCharacterRange: NSRange(location: last, length: 1))
            let rect = layoutManager.lineFragmentRect(forGlyphAt: layoutManager.glyphIndexForCharacter(at: last), effectiveRange: nil)
            let top = max(0, rect.maxY + textView.textContainerInset.height + 8 - clipView.bounds.height)
            if abs(top - clipView.bounds.origin.y) < 0.5 { break }
            clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: top))
            layOutVisibleText()
        }
    }

    private func layOutVisibleText() {
        guard let scrollView, let layoutManager = textView.layoutManager, let textContainer = textView.textContainer else { return }
        let visible = scrollView.contentView.bounds.offsetBy(dx: 0, dy: -textView.textContainerInset.height)
        layoutManager.ensureLayout(forBoundingRect: visible, in: textContainer)
    }

    /// Where the text laid out without gaps from the start ends.
    private var laidOutBottom: CGFloat {
        guard let layoutManager = textView.layoutManager else { return 0 }
        let first = layoutManager.firstUnlaidCharacterIndex()
        guard first > 0 else { return 0 }
        let glyph = layoutManager.glyphIndexForCharacter(at: min(first, textLength) - 1)
        return layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).maxY + textView.textContainerInset.height
    }

    /// Wrapped lines make the laid-out part taller than first assumed.
    private func growToFitText(_ coordinator: NativeCodeEditorView.Coordinator) {
        guard let layoutManager = textView.layoutManager else { return }
        let folds = coordinator.foldedLineRanges
        let laidOutLines = coordinator.lineIndex.lineCount(startingBefore: layoutManager.firstUnlaidCharacterIndex())
        let remaining = folds.row(ofLine: coordinator.currentLineStarts.count) - folds.row(ofLine: laidOutLines)
        let lineHeight = defaultLineHeight(in: layoutManager)
        growDocument(to: laidOutBottom + CGFloat(max(0, remaining)) * lineHeight + 8)
    }

    private func defaultLineHeight(in layoutManager: NSLayoutManager) -> CGFloat {
        layoutManager.defaultLineHeight(for: textView.font ?? .monospacedSystemFont(ofSize: 12, weight: .regular))
    }

    private func growDocument(to height: CGFloat) {
        guard height > frame.height else { return }
        frame.size.height = height
        gutterView.frame.size.height = height
        textView.frame.size.height = height
    }

    private var heldLinePosition: CGFloat? {
        guard let heldLine, heldLine.character < textLength, let layoutManager = textView.layoutManager else { return nil }
        let glyph = layoutManager.glyphIndexForCharacter(at: heldLine.character)
        return layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
    }

    /// A short scroll stays near text already on screen; a jump does not.
    private var isHeldLineNearScreen: Bool {
        guard let scrollView, let layoutManager = textView.layoutManager else { return true }
        let bounds = scrollView.contentView.bounds
        guard let heldLine else { return bounds.minY < bounds.height }
        guard heldLine.character < textLength else { return false }
        let glyph = layoutManager.glyphIndexForCharacter(at: heldLine.character)
        let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return line.maxY > bounds.minY - bounds.height && line.minY < bounds.maxY + bounds.height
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
    private func topVisibleLine() -> HeldLine? {
        guard let scrollView,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer,
              textLength > 0
        else { return nil }
        let clipView = scrollView.contentView
        let inset = textView.textContainerInset.height
        var held: HeldLine?
        placeText {
            // Finding a line lays it out, and that can move the text and the
            // view, so read both again until they stay put.
            for _ in 0..<Self.maxCorrections {
                layOutVisibleText()
                let top = clipView.bounds.origin.y
                guard top > 0 else { return held = nil }
                let glyph = layoutManager.glyphIndex(for: NSPoint(x: 0, y: top - inset), in: textContainer)
                let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                held = HeldLine(
                    character: layoutManager.characterIndexForGlyph(at: glyph),
                    offset: top - inset - line.minY,
                    position: line.minY
                )
                if clipView.bounds.origin.y == top { return }
            }
        }
        return held
    }

    private func putHeldLineAtTop() {
        guard let heldLine, heldLine.character < textLength,
              let scrollView, let layoutManager = textView.layoutManager
        else { return }
        let clipView = scrollView.contentView
        // Laying out the rest of the screen can move the line itself.
        for _ in 0..<Self.maxCorrections {
            layoutManager.ensureLayout(forCharacterRange: NSRange(location: heldLine.character, length: 1))
            let glyph = layoutManager.glyphIndexForCharacter(at: heldLine.character)
            let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let top = line.minY + textView.textContainerInset.height + heldLine.offset
            growDocument(to: top + clipView.bounds.height)
            if abs(top - clipView.bounds.origin.y) > 0.5 {
                clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: top))
            }
            layOutVisibleText()
            if clipView.bounds.origin.y == top, heldLinePosition == line.minY { break }
        }
        let position = heldLinePosition ?? 0
        self.heldLine?.position = position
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
        guard let layoutManager = textView.layoutManager else { return 400 }

        guard textLength > 0 else {
            let lineHeight = textView.font?.ascender.magnitude ?? 14
            return ceil(lineHeight + (textView.textContainerInset.height * 2) + 8)
        }

        var contentBottom = textBottom()
        if hasTextWithoutLayout, let coordinator = textView.editorCoordinator {
            // TextKit's guess can be a third of the real height, which would
            // stop scrolling there. No line outside a fold is shorter than this.
            let rows = coordinator.foldedLineRanges.row(ofLine: coordinator.currentLineStarts.count)
            contentBottom = max(contentBottom, CGFloat(rows) * defaultLineHeight(in: layoutManager))
        }
        return ceil(contentBottom + textView.textContainerInset.height + 8)
    }

    /// Where the last line ends. Without layout above it, that is a guess.
    private func textBottom() -> CGFloat {
        guard let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer,
              textLength > 0
        else { return 0 }

        let nsText = textView.string as NSString
        let tailRange = nsText.lineRange(for: NSRange(location: max(0, nsText.length - 1), length: 0))
        layoutManager.ensureLayout(forCharacterRange: tailRange)

        let tailGlyphRange = layoutManager.glyphRange(forCharacterRange: tailRange, actualCharacterRange: nil)
        let tailRect = layoutManager.boundingRect(forGlyphRange: tailGlyphRange, in: textContainer)
        let lineHeight = defaultLineHeight(in: layoutManager)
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
        return contentBottom
    }
}
