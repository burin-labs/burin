import AppKit
import XCTest
@testable import BurinApp

@MainActor
final class EditorLargeFileHarness {
    let scrollView: NSScrollView
    let textView: NativeEditorTextView
    let gutterView: GutterView
    let documentView: NativeEditorDocumentView
    let coordinator: NativeCodeEditorView.Coordinator
    private(set) var hostWindow: NSWindow?

    private let content: String
    private let nsContent: NSString
    private let lineStarts: [Int]

    init(content: String, language: String = "harn") {
        self.content = content
        self.nsContent = content as NSString
        self.lineStarts = NativeEditorSelectionEngine.lineStarts(in: content as NSString)

        let gutterData = GutterData()
        coordinator = NativeCodeEditorView.Coordinator(text: .constant(content), gutterData: gutterData)
        coordinator.viewportRecoveryScheduler = { _, work in work() }

        scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 1280, height: 900))
        Self.configureScrollView(scrollView)

        textView = NativeEditorTextView(frame: .zero)
        Self.configureTextView(textView, coordinator: coordinator, content: content)

        gutterView = GutterView(textView: textView, scrollView: scrollView)
        gutterView.lineNumberColor = .secondaryLabelColor
        gutterView.currentLineColor = .labelColor

        documentView = NativeEditorDocumentView(
            scrollView: scrollView,
            textView: textView,
            gutterView: gutterView
        )
        documentView.backgroundColor = .textBackgroundColor
        scrollView.documentView = documentView

        coordinator.textView = textView
        coordinator.scrollView = scrollView
        coordinator.documentView = documentView
        coordinator.gutterView = gutterView
        coordinator.language = language
        coordinator.themeColors = .builtIn(pack: .cornflowerGarden, scheme: .dark)
        coordinator.currentFont = textView.font ?? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        coordinator.defaultTextColor = .labelColor
        coordinator.detectFileIndentation(content)
        coordinator.applyGutterState(Self.makeGutterStateParams(content: content, language: language))
        coordinator.installObservers()
    }

    private static func configureScrollView(_ scrollView: NSScrollView) {
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        let clipView = NSClipView(frame: scrollView.bounds)
        clipView.postsBoundsChangedNotifications = true
        scrollView.postsFrameChangedNotifications = true
        scrollView.contentView = clipView
    }

    private static func configureTextView(
        _ textView: NativeEditorTextView,
        coordinator: NativeCodeEditorView.Coordinator,
        content: String
    ) {
        textView.editorCoordinator = coordinator
        textView.delegate = coordinator
        textView.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        textView.textColor = .labelColor
        textView.backgroundColor = .textBackgroundColor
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
        textView.responderTransitionAsyncScheduler = { work in work() }
        textView.responderTransitionScheduler = { _, work in work() }
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = []
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.heightTracksTextView = false
        textView.textContainer?.lineFragmentPadding = 0
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.layoutManager?.delegate = coordinator
        textView.string = content
    }

    private static func makeGutterStateParams(content: String, language: String) -> GutterStateParams {
        GutterStateParams(
            diagnostics: [],
            gitGutterInfo: nil,
            foldRanges: FoldRangeDetector.detectRanges(in: content, language: language),
            foldedLines: [],
            showBlame: false,
            blameLines: [],
            diffHighlightLines: [:],
            testLines: [:],
            breakpointLines: [],
            verifiedBreakpointLines: [],
            currentExecutionLine: nil,
            onFoldToggle: nil,
            onRunTest: nil,
            onBreakpointToggle: nil
        )
    }

    func installHostWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 900),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        // AppKit frees a window made in code when it closes; ARC would free it again.
        window.isReleasedWhenClosed = false
        window.contentView = scrollView
        window.makeFirstResponder(textView)
        window.makeKeyAndOrderFront(nil)
        hostWindow = window

        scrollView.layoutSubtreeIfNeeded()
        documentView.syncLayoutToViewport()
        gutterView.display()
        return window
    }

    func closeHostWindow() {
        guard let window = hostWindow else { return }
        window.orderOut(nil)
        window.close()
        hostWindow = nil
    }

    func simulateWindowFocusDidResign() {
        guard let window = hostWindow else { return }
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
    }

    func simulateWindowFocusDidBecome() {
        guard let window = hostWindow else { return }
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
    }

    func simulateWindowFocusLossAndReturn() {
        guard let window = hostWindow else { return }

        window.makeFirstResponder(nil)
        window.resignKey()
        simulateWindowFocusDidResign()
        window.makeKeyAndOrderFront(nil)
        _ = window.makeFirstResponder(textView)
        simulateWindowFocusDidBecome()
    }

    func simulateFocusChurn(
        iterations: Int,
        extraOffset: CGFloat = 1200,
        useRealWindowTransitions: Bool = false
    ) {
        guard iterations > 0 else { return }

        for _ in 0..<iterations {
            forceOverscrollPastBottomWithoutViewportSync(extra: extraOffset)
            if useRealWindowTransitions {
                simulateWindowFocusLossAndReturn()
            } else {
                simulateWindowFocusDidResign()
                simulateWindowFocusDidBecome()
            }
        }
    }

    func renderFirstScreen() {
        documentView.syncLayoutToViewport()
        coordinator.applyHighlighting()
        gutterView.display()
    }

    func scrollDown(lines: Int) {
        let targetLine = min(max(1, lines), lineStarts.count)
        let location = lineStarts[targetLine - 1]
        textView.scrollRangeToVisible(NSRange(location: location, length: 0))
        documentView.syncLayoutToViewport()
        coordinator.applyHighlighting()
        gutterView.display()
    }

    /// Collapses the lines between each 1-based pair.
    func fold(_ pairs: [(start: Int, end: Int)]) {
        coordinator.foldRanges = pairs.map { FoldRange(startLine: $0.start - 1, endLine: $0.end - 1, kind: .braces) }
        coordinator.foldedLines = Set(pairs.map { $0.start - 1 })
        coordinator.applyFoldVisuals()
        documentView.syncLayoutToViewport()
    }

    func setWidth(_ width: CGFloat) {
        scrollView.setFrameSize(NSSize(width: width, height: scrollView.frame.height))
        scrollView.tile()
        documentView.syncLayoutToViewport()
    }

    func insert(_ text: String, at location: Int) {
        textView.replaceCharacters(in: NSRange(location: location, length: 0), with: text)
        textView.didChangeText()
    }

    /// Forces the whole layout in one call, outside the app's own gradual one.
    func layOutWholeFile() {
        guard let container = textView.textContainer else { return }
        textView.layoutManager?.ensureLayout(for: container)
    }

    /// Lets the queued slices finish, however busy the Mac is.
    func waitForLayout() {
        let deadline = Date().addingTimeInterval(30)
        while unlaidCharacter != nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    func isOnScreen(_ character: Int) -> Bool { visibleCharacters.contains(character) }

    /// The first line on screen, as it reads now.
    var firstVisibleText: String {
        let text = textView.string as NSString
        return text.substring(with: text.lineRange(for: NSRange(location: visibleCharacters.lowerBound, length: 0)))
    }

    func insertAtEnd(_ text: String) {
        let location = nsContent.length
        let range = NSRange(location: location, length: 0)
        textView.setSelectedRange(range)
        if textView.shouldChangeText(in: range, replacementString: text) {
            textView.replaceCharacters(in: range, with: text)
            textView.didChangeText()
        }
    }

    /// Types at the middle line with that line in view, then runs the
    /// highlight pass the edit scheduled.
    func typeInMiddle(_ text: String) {
        let location = lineStarts[lineStarts.count / 2]
        let range = NSRange(location: location, length: 0)
        textView.scrollRangeToVisible(range)
        documentView.syncLayoutToViewport()
        textView.setSelectedRange(range)
        if textView.shouldChangeText(in: range, replacementString: text) {
            textView.replaceCharacters(in: range, with: text)
            textView.didChangeText()
        }
        coordinator.applyHighlighting()
    }

    func forceOverscrollPastBottom(extra: CGFloat = 1200) {
        let overscrolledOrigin = NSPoint(x: 0, y: maxScrollOffsetY + extra)
        scrollView.contentView.scroll(to: overscrolledOrigin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        documentView.syncLayoutToViewport()
        coordinator.applyHighlighting()
        gutterView.display()
    }

    func forceOverscrollPastBottomWithoutViewportSync(extra: CGFloat = 1200) {
        let overscrolledOrigin = NSPoint(x: 0, y: maxScrollOffsetY + extra)
        scrollView.contentView.scroll(to: overscrolledOrigin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    func refreshViewportAfterWindowActivation() {
        coordinator.refreshViewportAfterWindowActivation()
    }

    func setScrollOffsetY(_ offsetY: CGFloat) {
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: offsetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    func setSystemScrollOffsetY(_ offsetY: CGFloat) {
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: offsetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    func simulateResponderScrollJump(to offsetY: CGFloat) {
        textView.preserveVisibleOriginForResponderTransition {
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: offsetY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    var currentScrollOffsetY: CGFloat {
        scrollView.contentView.bounds.origin.y
    }

    var maxScrollOffsetY: CGFloat {
        max(0, documentView.frame.height - scrollView.contentView.bounds.height)
    }

    var visibleMaxY: CGFloat {
        scrollView.contentView.bounds.maxY
    }

    var documentHeight: CGFloat {
        documentView.frame.height
    }

    var verticalScrollerFloatValue: CGFloat {
        CGFloat(scrollView.verticalScroller?.floatValue ?? 0)
    }

    var expectedVerticalScrollerFloatValue: CGFloat {
        let maxOffset = maxScrollOffsetY
        guard maxOffset > 0 else { return 0 }
        return currentScrollOffsetY / maxOffset
    }

    /// 1-based lines whose text is inside the visible area.
    var visibleLines: ClosedRange<Int> {
        let characters = visibleCharacters
        let first = lineStarts.lastIndex { $0 <= characters.lowerBound } ?? 0
        let last = lineStarts.lastIndex { $0 <= characters.upperBound } ?? 0
        return (first + 1)...(last + 1)
    }

    /// Empty space between the last visible line and the bottom of the view.
    var lastVisibleLineGap: CGFloat {
        guard let layoutManager = textView.layoutManager else { return .greatestFiniteMagnitude }
        let glyph = layoutManager.glyphIndexForCharacter(at: visibleCharacters.upperBound)
        let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return visibleMaxY - line.maxY - textView.textContainerOrigin.y
    }

    var unlaidCharacter: Int? {
        guard let first = textView.layoutManager?.firstUnlaidCharacterIndex(), first < nsContent.length else { return nil }
        return first
    }

    /// Runs the main loop until the whole file is laid out. A slow machine
    /// needs far longer than a fast one, so this waits for it to happen.
    func finishLayout(timeout: TimeInterval = 60, file: StaticString = #filePath, line: UInt = #line) {
        let start = Date()
        let deadline = start.addingTimeInterval(timeout)
        while unlaidCharacter != nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        print("Layout of \(nsContent.length) characters finished after \(String(format: "%.2f", -start.timeIntervalSinceNow)) s")
        XCTAssertNil(unlaidCharacter, "the file was never fully laid out", file: file, line: line)
    }

    private var visibleCharacters: ClosedRange<Int> {
        guard let layoutManager = textView.layoutManager, let container = textView.textContainer else { return 0...0 }
        let rect = scrollView.contentView.bounds.offsetBy(dx: 0, dy: -textView.textContainerOrigin.y)
        let glyphs = layoutManager.glyphRange(forBoundingRect: rect, in: container)
        let characters = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        return characters.location...max(characters.location, NSMaxRange(characters) - 1)
    }

    var lastLineGapToVisibleBottom: CGFloat {
        guard let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer
        else {
            return .greatestFiniteMagnitude
        }

        let lastLineRange = nsContent.lineRange(for: NSRange(location: max(0, nsContent.length - 1), length: 0))
        let glyphRange = layoutManager.glyphRange(forCharacterRange: lastLineRange, actualCharacterRange: nil)
        let lineRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        let lineBottom = lineRect.maxY + textView.textContainerOrigin.y
        return max(0, visibleMaxY - lineBottom)
    }
}
