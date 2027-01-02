//
//  NativeCodeEditorView+TextCoordinator.swift
//  burin
//
//  Coordinator declaration plus lifecycle and NSTextViewDelegate hooks:
//  state, init/deinit, observer wiring, text-changed/selection-changed
//  delegate methods, and the notification-observer fan-out that routes
//  external editor commands into the coordinator. Per-domain helpers
//  live in `NativeCodeEditorView+TextCoordinator+*.swift`.
//

import AppKit
import Combine
import LSPClient
import SwiftUI

/// Direction for line-move operations (top-level to avoid SwiftLint nesting).
enum EditorMoveDirection { case up, down }

/// Pending editor key chords that need one follow-up key event.
enum NativeEditorPendingChord { case commandK }

/// Interaction state for a predicted next-edit candidate.
enum NextEditPreviewPhase { case available, previewing }

/// Bundled parameters for gutter state updates (avoids exceeding parameter count limit).
struct GutterStateParams {
    let diagnostics: [DiagnosticEntry]
    let gitGutterInfo: GitGutterInfo?
    let foldRanges: [FoldRange]
    let foldedLines: Set<Int>
    let showBlame: Bool
    let blameLines: [BlameLine]
    let diffHighlightLines: [Int: DiffLineHighlight]
    let testLines: [Int: TestItem]
    let breakpointLines: Set<Int>
    let verifiedBreakpointLines: Set<Int>
    let currentExecutionLine: Int?
    let allowsBreakpointInteraction: Bool
    let breakpointSuppressionReason: String?
    let onFoldToggle: ((Int) -> Void)?
    let onRunTest: ((TestItem) -> Void)?
    let onBreakpointToggle: ((Int) -> Void)?

    init(
        diagnostics: [DiagnosticEntry],
        gitGutterInfo: GitGutterInfo?,
        foldRanges: [FoldRange],
        foldedLines: Set<Int>,
        showBlame: Bool,
        blameLines: [BlameLine],
        diffHighlightLines: [Int: DiffLineHighlight],
        testLines: [Int: TestItem],
        breakpointLines: Set<Int>,
        verifiedBreakpointLines: Set<Int>,
        currentExecutionLine: Int?,
        allowsBreakpointInteraction: Bool = true,
        breakpointSuppressionReason: String? = nil,
        onFoldToggle: ((Int) -> Void)?,
        onRunTest: ((TestItem) -> Void)?,
        onBreakpointToggle: ((Int) -> Void)?
    ) {
        self.diagnostics = diagnostics
        self.gitGutterInfo = gitGutterInfo
        self.foldRanges = foldRanges
        self.foldedLines = foldedLines
        self.showBlame = showBlame
        self.blameLines = blameLines
        self.diffHighlightLines = diffHighlightLines
        self.testLines = testLines
        self.breakpointLines = breakpointLines
        self.verifiedBreakpointLines = verifiedBreakpointLines
        self.currentExecutionLine = currentExecutionLine
        self.allowsBreakpointInteraction = allowsBreakpointInteraction
        self.breakpointSuppressionReason = breakpointSuppressionReason
        self.onFoldToggle = onFoldToggle
        self.onRunTest = onRunTest
        self.onBreakpointToggle = onBreakpointToggle
    }
}

extension NativeCodeEditorView {
    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate, @preconcurrency NSLayoutManagerDelegate,
        @preconcurrency NSTextStorageDelegate {
        @Binding var text: String
        let gutterData: GutterData
        var keybindingsManager: KeybindingsManager?

        weak var textView: NativeEditorTextView? {
            didSet {
                guard textView !== oldValue, let storage = textView?.textStorage else { return }
                storage.delegate = self
                lineIndex.rebuild(from: storage.mutableString)
            }
        }
        /// Line starts and native text of `textView`, updated by every edit to
        /// its storage: typing, paste, undo, and text set from the document.
        let lineIndex: EditorLineIndex
        weak var scrollView: NSScrollView?
        weak var documentView: NativeEditorDocumentView?
        weak var gutterView: GutterView?

        var viewportRecoveryScheduler: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                MainActor.assumeIsolated { work() }
            }
        }
        var filePath: String?
        var isUpdatingFromTextView = false
        /// The last text of this editor that the document has, or of the document
        /// that this editor has. Either can be ahead: characters an input method
        /// is still composing are not the document's yet, and what an agent
        /// changed meanwhile is not this editor's.
        var documentText = ""
        var pane: EditorPane?
        weak var document: DocumentModel? {
            didSet {
                guard document !== oldValue else { return }
                // The document records every change itself.
                textView?.allowsUndo = document == nil
                documentChanges = document?.didChange.sink { [weak self] in self?.documentDidChange() }
            }
        }
        private var documentChanges: AnyCancellable?
        /// Set while this pane is the one that files open in.
        weak var selection: SelectedFile? {
            didSet {
                guard selection !== oldValue else { return }
                keyboardRequests = selection?.keyboardRequested.sink { [weak self] in self?.takeKeyboardSoon() }
                if selection != nil { takeKeyboardSoon() }
            }
        }
        private var keyboardRequests: AnyCancellable?
        /// While undo or redo, chosen in this editor, changes the document.
        var isGoingThroughHistory = false
        /// While the text view takes a change made outside it.
        var isTakingOutsideChange = false
        var language: String = ""
        var themeColors: ThemeColors?
        var currentFont: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular)
        var defaultTextColor: NSColor = .labelColor
        var diagnostics: [DiagnosticEntry] = []
        var diffHighlightLines: [Int: DiffLineHighlight] = [:]
        var enableGhostText = false
        var foldRanges: [FoldRange] = []
        var foldedLines: Set<Int> = []
        var lastAppliedFoldedLines: Set<Int> = []
        var editorActionHandler: ((EditorAction) -> Void)?
        var isFocusedPane = true
        var onFocus: (() -> Void)?
        var breakpointCommandHandler: ((Int) -> Void)?
        let syntax: DocumentSyntax
        /// Nil once the editor is gone.
        private(set) var syntaxUpdates: AnyCancellable?
        var isHighlighting = false
        var highlightScheduleToken = UUID()
        var isViewportHighlightScheduled = false
        var lastViewportHighlight: TimeInterval = 0
        var highlightGeneration: Int = 0
        var lastAppliedHighlightGeneration: Int = -1
        var lastHighlightedWorkRange: NSRange?
        /// Cached hidden character ranges for the layout manager delegate to collapse.
        var cachedHiddenRanges: [NSRange] = []
        /// Last-known caret/selection state for each agent cursor, keyed by
        /// peer id. Drawn by `cursorOverlay`; pruned by `cursorPruneTimer`
        /// when a cursor goes silent past `RemoteCursorOverlay.staleThreshold`.
        var remoteCursors: [String: RemoteCursorState] = [:]
        weak var cursorOverlay: RemoteCursorOverlay?
        // `nonisolated(unsafe)` cleanup handles (timers, NSEvent monitors,
        // notification tokens): written only on the main actor; also read in
        // `deinit`, which has exclusive access to the dying instance.
        nonisolated(unsafe) var cursorPruneTimer: Timer?
        private var detectedIndent: String?
        private var settingsIndent: String = "    "
        var cmdHoverRange: NSRange?
        var cmdHoverDefinitionTask: Task<Void, Never>?
        nonisolated(unsafe) var hoverTimer: Timer?
        var lastHoverCharIndex: Int = -1
        /// A new number for each box asked for. An answer to an older one is dropped.
        var hoverRequest = 0
        let autocompletePopup = AutocompletePopup()
        var completionDebounceTimer: Timer?
        var completionWordStart: Int = 0
        var ghostText: String?
        var ghostTextInsertionLocation: Int = 0
        var ghostTextService: GhostTextService?
        var ghostTextDebounceTimer: Timer?
        var ghostTextReplayHandle: InlineCompletionReplayRecorder.Handle?
        var ghostTextShownAt: Date?
        var ghostTextSourceContent: String?
        weak var ghostTextOverlay: NSTextField?
        var pendingNextEditSeed: NextEditPredictionSeed?
        var nextEditChain: NextEditPredictionChain?
        var nextEditPreviewPhase: NextEditPreviewPhase = .available
        var nextEditReplayHandle: InlineCompletionReplayRecorder.Handle?
        var nextEditShownAt: Date?
        var nextEditShownCandidateID: String?
        weak var nextEditOverlay: NSTextField?
        var nextEditHighlightedRange: NSRange?
        var isApplyingNextEditPrediction = false
        var isSelectingNextEditPrediction = false
        nonisolated(unsafe) var localMouseMonitor: Any?
        nonisolated(unsafe) var localMouseDragMonitor: Any?
        nonisolated(unsafe) var localMouseUpMonitor: Any?
        nonisolated(unsafe) var localMouseMoveMonitor: Any?
        nonisolated(unsafe) var localFlagsMonitor: Any?
        var hoverEvalController: HoverEvalController?
        var columnSelectionAnchor: Int?
        var optionMouseDownSelections: [NSRange] = []
        var optionMouseDownCaretLocation: Int?
        var isColumnSelecting = false
        var pendingChord: NativeEditorPendingChord?
        private nonisolated(unsafe) var boundsObserver: NSObjectProtocol?
        private nonisolated(unsafe) var frameObserver: NSObjectProtocol?
        nonisolated(unsafe) var notificationObservers: [NSObjectProtocol] = []

        init(
            text: Binding<String>,
            gutterData: GutterData,
            syntax: DocumentSyntax = DocumentSyntax(),
            lineIndex: EditorLineIndex = EditorLineIndex()
        ) {
            self._text = text
            self.gutterData = gutterData
            self.syntax = syntax
            self.lineIndex = lineIndex
            super.init()
            syntaxUpdates = syntax.didCatchUp.sink { [weak self] in
                self?.invalidateHighlighting()
                self?.applyHighlighting()
            }
        }

        /// Something may still hold this after its view is gone. It must not ask
        /// for colors then, or the syntax tree would stay for nobody.
        func stopColoring() {
            syntaxUpdates = nil
            syntax.removeViewer(self)
        }

        var effectiveIndent: String {
            detectedIndent ?? settingsIndent
        }

        func detectFileIndentation(_ content: String) {
            let defaults = UserDefaults.standard
            let useSpaces = defaults.object(forKey: "burin_formatter_useSpacesForTabs") == nil
                ? true
                : defaults.bool(forKey: "burin_formatter_useSpacesForTabs")
            let savedTabSize = defaults.integer(forKey: "burin_formatter_tabSize")
            let tabSize = savedTabSize > 0 ? savedTabSize : 4
            let autoDetect = defaults.object(forKey: "burin_formatter_autoDetectIndentation") == nil
                ? true
                : defaults.bool(forKey: "burin_formatter_autoDetectIndentation")

            settingsIndent = useSpaces ? String(repeating: " ", count: tabSize) : "\t"
            guard autoDetect else {
                detectedIndent = nil
                return
            }
            let (usesSpaces, size) = MainActor.assumeIsolated {
                FormatterService.shared.detectIndentation(in: content, fallbackTabSize: tabSize)
            }
            detectedIndent = usesSpaces ? String(repeating: " ", count: size) : "\t"
        }

        // Plain (nonisolated) deinit on purpose: an `isolated`-annotated deinit aborts on
        // pre-macOS-26 Swift runtimes when the last release happens in a
        // synchronous context (swiftlang/swift#85663). Cleanup here matches
        // the pre-Swift-6-cutover deinit body.
        deinit {
            if let boundsObserver {
                NotificationCenter.default.removeObserver(boundsObserver)
            }
            if let frameObserver {
                NotificationCenter.default.removeObserver(frameObserver)
            }
            for observer in notificationObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            if let localMouseMonitor {
                NSEvent.removeMonitor(localMouseMonitor)
            }
            if let localMouseDragMonitor {
                NSEvent.removeMonitor(localMouseDragMonitor)
            }
            if let localMouseUpMonitor {
                NSEvent.removeMonitor(localMouseUpMonitor)
            }
            if let localMouseMoveMonitor {
                NSEvent.removeMonitor(localMouseMoveMonitor)
            }
            if let localFlagsMonitor {
                NSEvent.removeMonitor(localFlagsMonitor)
            }
            hoverTimer?.invalidate()
            cmdHoverDefinitionTask?.cancel()
            cursorPruneTimer?.invalidate()
        }

        func installObservers() {
            guard let scrollView else { return }

            if let boundsObserver {
                NotificationCenter.default.removeObserver(boundsObserver)
            }
            if let frameObserver {
                NotificationCenter.default.removeObserver(frameObserver)
            }

            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    if let window = self?.textView?.window { HoverTooltipWindow.dismiss(in: window) }
                    self?.documentView?.clampScrollOffsetToDocumentBounds()
                    self?.documentView?.showTextAtScrollPosition()
                    self?.scheduleViewportHighlighting()
                    self?.gutterView?.needsDisplay = true
                }
            }

            // Not the scroll view's own frame: a scroll bar that takes up width
            // leaves that alone and narrows only the part that shows text.
            frameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.documentView?.syncLayoutToViewport()
                    self?.applyHighlighting()
                    self?.gutterView?.needsDisplay = true
                }
            }

            installNotificationObservers()

            if let textView, hoverEvalController == nil {
                hoverEvalController = HoverEvalController(textView: textView)
            }
        }

        func setupEventMonitors() {
            if let localMouseMonitor {
                NSEvent.removeMonitor(localMouseMonitor)
            }
            if let localMouseDragMonitor {
                NSEvent.removeMonitor(localMouseDragMonitor)
            }
            if let localMouseUpMonitor {
                NSEvent.removeMonitor(localMouseUpMonitor)
            }
            if let localMouseMoveMonitor {
                NSEvent.removeMonitor(localMouseMoveMonitor)
            }
            if let localFlagsMonitor {
                NSEvent.removeMonitor(localFlagsMonitor)
            }

            localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
                self?.handleMouseDown(event) ?? event
            }

            localMouseDragMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged]) { [weak self] event in
                self?.handleMouseDragged(event) ?? event
            }

            localMouseUpMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] event in
                self?.handleMouseUp(event) ?? event
            }

            textView?.window?.acceptsMouseMovedEvents = true
            localMouseMoveMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
                self?.handleMouseMoved(event) ?? event
            }

            localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged]) { [weak self] event in
                if self?.usesDefinitionHover(event.modifierFlags) != true {
                    self?.clearCmdHoverUnderline()
                    if HoverTooltipWindow.current?.isAtCaret != true { HoverTooltipWindow.dismiss() }
                }
                return event
            }
        }

        func refreshViewportAfterWindowActivation() {
            documentView?.syncLayoutToViewport(focusRecovery: true)
            documentView?.synchronizeScrollViewChrome()
            scheduleHighlighting(delay: 0.03)
            gutterView?.needsDisplay = true
            viewportRecoveryScheduler(0.05) { [weak self] in
                guard let self else { return }
                self.documentView?.syncLayoutToViewport(focusRecovery: true)
                self.documentView?.synchronizeScrollViewChrome()
            }
        }

        func applyGutterState(_ params: GutterStateParams) {
            gutterData.diagnosticMarks = Dictionary(uniqueKeysWithValues: params.diagnostics.gutterMarks().map { ($0.id, $0) })
            gutterData.gitLineStatus = params.gitGutterInfo?.lineStatus ?? [:]
            gutterData.foldableLines = Set(params.foldRanges.map(\.startLine))
            gutterData.foldedLines = params.foldedLines
            gutterData.diffHighlightLines = params.diffHighlightLines
            gutterData.testLines = params.testLines
            self.foldRanges = params.foldRanges
            self.foldedLines = params.foldedLines

            gutterView?.diagnosticMarks = gutterData.diagnosticMarks
            gutterView?.gitLineStatus = gutterData.gitLineStatus
            gutterView?.foldableLines = gutterData.foldableLines
            gutterView?.foldedLines = gutterData.foldedLines
            gutterView?.hiddenFoldBodyLines = hiddenFoldBodyLines()
            gutterView?.updateBlame(params.blameLines, show: params.showBlame)
            gutterView?.updateBreakpoints(params.breakpointLines, verified: params.verifiedBreakpointLines)
            gutterView?.updateExecutionLine(params.currentExecutionLine)
            gutterView?.allowsBreakpointInteraction = params.allowsBreakpointInteraction
            gutterView?.breakpointSuppressionReason = params.breakpointSuppressionReason
            gutterView?.onFoldToggle = params.onFoldToggle
            gutterView?.onRunTest = params.onRunTest
            gutterView?.onBreakpointToggle = params.onBreakpointToggle
            gutterView?.needsDisplay = true

            // Mirror the gutter's execution highlight into the textView
            // so the row reads as a single yellow band across both panes.
            if textView?.executionHighlightLine != params.currentExecutionLine {
                textView?.executionHighlightLine = params.currentExecutionLine
                textView?.needsDisplay = true
            }
        }

    }
}
