//
//  LineNumberRulerView.swift → GutterView
//  burin
//
//  Plain NSView-based line number gutter that sits alongside the NSScrollView.
//  Avoids NSRulerView which conflicts with SwiftUI's layout management.
//  Supports diagnostic gutter marks, git status, fold indicators, and blame.
//

import AppKit

class GutterView: NSView {

    weak var gutterTextView: NSTextView?
    weak var gutterScrollView: NSScrollView?
    let baseGutterWidth: CGFloat = 62
    private let blameColumnWidth: CGFloat = 160
    private let leadingActionLaneWidth: CGFloat = 14
    private let gitIndicatorBarWidth: CGFloat = 3
    private let gitIndicatorGapToFoldLane: CGFloat = 6
    private let gitIndicatorReservedWidth: CGFloat = 5
    private let trailingFoldLaneWidth: CGFloat = 14
    private let trailingPadding: CGFloat = 6
    var lineNumberColor: NSColor = .secondaryLabelColor
    var currentLineColor: NSColor = .labelColor
    var diagnosticMarks: [Int: DiagnosticGutterMark] = [:]  // 0-based line → mark
    var gitLineStatus: [Int: GitLineStatus] = [:]  // 1-based line → status
    var foldableLines: Set<Int> = []  // 0-based start lines that have fold ranges
    var foldedLines: Set<Int> = []    // 0-based start lines that are currently folded
    var hiddenFoldBodyLines: Set<Int> = []  // 0-based body lines hidden by folding
    var blameLines: [Int: BlameLine] = [:]  // 1-based line → blame info
    private(set) var showBlame: Bool = false
    var breakpointLines: Set<Int> = []  // 1-based lines with breakpoints
    var verifiedBreakpoints: Set<Int> = []  // 1-based lines with verified breakpoints
    var currentExecutionLine: Int?  // 1-based line where debugger is paused
    var allowsBreakpointInteraction = true {
        didSet {
            if !allowsBreakpointInteraction {
                breakpointHoverLine = nil
            }
            updateBreakpointAccessibility()
            needsDisplay = true
        }
    }
    var breakpointSuppressionReason: String? {
        didSet {
            updateBreakpointAccessibility()
        }
    }
    var testLines: [Int: TestItem] = [:]  // 0-based line → test item
    var diffHighlightLines: [Int: DiffLineHighlight] = [:]  // 1-based line → diff highlight
    var onDiagnosticTap: ((Int) -> Void)?  // 1-based line
    var onFoldToggle: ((Int) -> Void)?     // 0-based line
    var onBreakpointToggle: ((Int) -> Void)?  // 1-based line
    var onRunTest: ((TestItem) -> Void)?
    /// 1-based line currently under the cursor in the breakpoint lane.
    /// When set, drawAllMarksForLine renders a faded "preview" circle on
    /// that line so the click target is visible (VS Code-style).
    private(set) var breakpointHoverLine: Int?
    private var breakpointTrackingArea: NSTrackingArea?
    private var visibleLineHitRegions: [(range: ClosedRange<CGFloat>, lineNumber: Int)] = []
    private var lastPostedVisibleRange: ClosedRange<Int>?
    private var lastPostedVisibleFilePath: String?
    private lazy var regularLineNumberFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
    private lazy var currentLineNumberFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
    private var lineNumberWidthCache: [Int: CGFloat] = [:]

    var gutterWidth: CGFloat {
        showBlame ? baseGutterWidth + blameColumnWidth : baseGutterWidth
    }

    private var lineNumberAreaWidth: CGFloat {
        showBlame ? baseGutterWidth : bounds.width
    }

    private var lineNumberRightEdge: CGFloat {
        lineNumberAreaWidth - trailingFoldLaneWidth - trailingPadding - gitIndicatorReservedWidth - gitIndicatorGapToFoldLane
    }

    private var foldLaneMinX: CGFloat {
        lineNumberAreaWidth - trailingFoldLaneWidth - 2
    }

    private var foldLaneMaxX: CGFloat {
        lineNumberAreaWidth - 2
    }

    private var gitIndicatorX: CGFloat {
        foldLaneMinX - gitIndicatorGapToFoldLane - gitIndicatorBarWidth
    }

    init(textView: NSTextView, scrollView: NSScrollView) {
        self.gutterTextView = textView
        self.gutterScrollView = scrollView
        super.init(frame: NSRect(x: 0, y: 0, width: 62, height: 100))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateBlame(_ lines: [BlameLine], show: Bool) {
        showBlame = show
        blameLines = Dictionary(uniqueKeysWithValues: lines.map { ($0.lineNumber, $0) })
        blameGroupFirstLines.removeAll()
        if show && !lines.isEmpty {
            computeBlameGroups()
        }
        let newWidth = gutterWidth
        if frame.width != newWidth {
            frame.size.width = newWidth
            superview?.needsLayout = true
        }
        needsDisplay = true
    }

    @objc func scrollViewDidScroll() {
        needsDisplay = true
    }

    @objc func textDidChange() {
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let signpostState = EditorPerfSignposts.begin("DrawGutter")
        defer { EditorPerfSignposts.end("DrawGutter", signpostState) }
        guard let textView = gutterTextView,
              let scrollView = gutterScrollView,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer else { return }

        drawGutterBackground(dirtyRect: dirtyRect, textView: textView)

        let content = textView.string
        guard !content.isEmpty else {
            drawLineNumber(1, at: textView.textContainerInset.height, isCurrent: true)
            return
        }

        let nsString = content as NSString
        let visibleRect = scrollView.contentView.bounds
        let visibleGlyphRange = layoutManager.glyphRange(forBoundingRect: visibleRect, in: textContainer)
        let visibleCharRange = layoutManager.characterRange(forGlyphRange: visibleGlyphRange, actualGlyphRange: nil)

        let lineStarts = NativeEditorSelectionEngine.lineStarts(in: nsString)
        let currentLineNumber = NativeEditorSelectionEngine.lineColumn(at: textView.selectedRange.location, in: nsString, lineStarts: lineStarts).line + 1
        visibleLineHitRegions.removeAll(keepingCapacity: true)

        var lineNumber = NativeEditorSelectionEngine.lineColumn(at: visibleCharRange.location, in: nsString, lineStarts: lineStarts).line + 1
        var charIndex = visibleCharRange.location
        let endChar = NSMaxRange(visibleCharRange)
        var firstVisibleLine = Int.max
        var lastVisibleLine = 0

        while charIndex < endChar {
            let lineRange = nsString.lineRange(for: NSRange(location: charIndex, length: 0))
            let glyphRange = layoutManager.glyphRange(forCharacterRange: lineRange, actualCharacterRange: nil)
            var lineRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
            lineRect.origin.y += textView.textContainerInset.height
            // GutterView is embedded in document coordinates, so the clip view
            // already handles scroll translation. Subtracting visibleRect.origin.y
            // here double-applies vertical scroll and causes apparent jitter.
            let yInGutter = lineRect.origin.y

            drawAllMarksForLine(
                lineNumber,
                at: yInGutter,
                height: lineRect.height,
                currentLine: currentLineNumber,
                lineIdx: lineNumber - 1
            )

            if !hiddenFoldBodyLines.contains(lineNumber - 1) {
                visibleLineHitRegions.append(
                    (range: yInGutter...(yInGutter + max(1, lineRect.height)), lineNumber: lineNumber)
                )
            }

            firstVisibleLine = min(firstVisibleLine, lineNumber)
            lastVisibleLine = max(lastVisibleLine, lineNumber)

            charIndex = NSMaxRange(lineRange)
            lineNumber += 1
        }

        postVisibleRange(first: firstVisibleLine, last: lastVisibleLine, scrollView: scrollView)
    }

    private func drawGutterBackground(dirtyRect: NSRect, textView: NSTextView) {
        textView.backgroundColor.setFill()
        dirtyRect.fill()

        let sepX = bounds.width - 0.5
        NSColor.separatorColor.withAlphaComponent(0.3).setStroke()
        let sepPath = NSBezierPath()
        sepPath.move(to: NSPoint(x: sepX, y: dirtyRect.minY))
        sepPath.line(to: NSPoint(x: sepX, y: dirtyRect.maxY))
        sepPath.lineWidth = 0.5
        sepPath.stroke()

        if showBlame {
            let blameSepX = baseGutterWidth - 0.5
            NSColor.separatorColor.withAlphaComponent(0.15).setStroke()
            let blameSepPath = NSBezierPath()
            blameSepPath.move(to: NSPoint(x: blameSepX, y: dirtyRect.minY))
            blameSepPath.line(to: NSPoint(x: blameSepX, y: dirtyRect.maxY))
            blameSepPath.lineWidth = 0.5
            blameSepPath.stroke()
        }
    }

    private func drawAllMarksForLine(_ lineNumber: Int, at y: CGFloat, height: CGFloat, currentLine: Int, lineIdx: Int) {
        guard !hiddenFoldBodyLines.contains(lineIdx) else { return }

        if let diffHL = diffHighlightLines[lineNumber] {
            let diffColor: NSColor = diffHL == .added
                ? BurinColors.AppKit.diffAddedStrong
                : BurinColors.AppKit.diffRemovedStrong
            diffColor.setFill()
            NSRect(x: 0, y: y, width: 3, height: height).fill()
        }

        drawLineNumber(lineNumber, at: y, isCurrent: lineNumber == currentLine, lineHeight: height)

        if let status = gitLineStatus[lineNumber] {
            drawGitGutterMark(status, lineNumber: lineNumber, at: y, lineHeight: height)
        }
        if let mark = diagnosticMarks[lineIdx] {
            drawDiagnosticMark(mark, at: y, lineHeight: height)
        }
        if testLines[lineIdx] != nil {
            drawTestPlayButton(at: y, lineHeight: height)
        }
        if foldableLines.contains(lineIdx) {
            drawFoldIndicator(at: y, lineHeight: height, isFolded: foldedLines.contains(lineIdx))
        }
        if allowsBreakpointInteraction, breakpointLines.contains(lineNumber) {
            drawBreakpointMark(at: y, lineHeight: height, verified: verifiedBreakpoints.contains(lineNumber))
        } else if allowsBreakpointInteraction, lineNumber == breakpointHoverLine {
            // Discoverability cue: only draw the preview when no real
            // breakpoint exists on that line, so we don't double-draw.
            drawBreakpointPreview(at: y, lineHeight: height)
        }
        if lineNumber == currentExecutionLine {
            drawExecutionLineMark(at: y, lineHeight: height)
        }
        if showBlame {
            drawBlameAnnotation(lineNumber: lineNumber, at: y, lineHeight: height)
        }
    }

    private func drawTestPlayButton(at y: CGFloat, lineHeight: CGFloat) {
        let playSize: CGFloat = 9
        let playX: CGFloat = 3
        let playY = y + (lineHeight - playSize) / 2
        NSColor.systemGreen.withAlphaComponent(0.6).setFill()
        let path = NSBezierPath()
        path.move(to: NSPoint(x: playX, y: playY))
        path.line(to: NSPoint(x: playX + playSize, y: playY + playSize / 2))
        path.line(to: NSPoint(x: playX, y: playY + playSize))
        path.close()
        path.fill()
    }

    private func postVisibleRange(first: Int, last: Int, scrollView: NSScrollView) {
        guard first <= last else { return }
        let visibleRange = first...last
        let filePath = scrollView.identifier?.rawValue ?? ""
        guard lastPostedVisibleRange != visibleRange || lastPostedVisibleFilePath != filePath else { return }
        lastPostedVisibleRange = visibleRange
        lastPostedVisibleFilePath = filePath
        NotificationCenter.default.post(
            name: .editorVisibleRangeChanged,
            object: nil,
            userInfo: [
                "firstLine": first,
                "lastLine": last,
                "filePath": filePath
            ]
        )
    }

    private func drawLineNumber(_ number: Int, at y: CGFloat, isCurrent: Bool, lineHeight: CGFloat = 14) {
        let string = "\(number)" as NSString
        let font = isCurrent ? currentLineNumberFont : regularLineNumberFont
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: isCurrent ? currentLineColor : lineNumberColor
        ]
        let width = cachedLineNumberWidth(for: number, attributes: attrs)
        let textHeight = font.boundingRectForFont.height
        let x = lineNumberRightEdge - width
        let textY = y + (lineHeight - textHeight) / 2
        string.draw(at: NSPoint(x: x, y: textY), withAttributes: attrs)
    }

    private func cachedLineNumberWidth(for number: Int, attributes: [NSAttributedString.Key: Any]) -> CGFloat {
        let digitCount = max(1, String(number).count)
        if let cachedWidth = lineNumberWidthCache[digitCount] {
            return cachedWidth
        }

        let sample = String(repeating: "8", count: digitCount) as NSString
        let width = ceil(sample.size(withAttributes: attributes).width)
        lineNumberWidthCache[digitCount] = width
        return width
    }

    private func drawGitGutterMark(_ status: GitLineStatus, lineNumber: Int, at y: CGFloat, lineHeight: CGFloat) {
        let x = gitIndicatorX
        let color: NSColor
        switch status {
        case .added:    color = .systemGreen
        case .modified: color = .systemBlue
        case .deleted:  color = .systemRed
        }

        color.setFill()

        if status == .deleted {
            let path = NSBezierPath()
            let midY = y + lineHeight / 2
            path.move(to: NSPoint(x: x + gitIndicatorBarWidth, y: midY - 3))
            path.line(to: NSPoint(x: x - 2, y: midY))
            path.line(to: NSPoint(x: x + gitIndicatorBarWidth, y: midY + 3))
            path.close()
            path.fill()
        } else {
            let previousStatus = gitLineStatus[lineNumber - 1]
            let nextStatus = gitLineStatus[lineNumber + 1]
            let isContinuousSegment = previousStatus == status || nextStatus == status
            let rect = NSRect(x: x, y: y, width: gitIndicatorBarWidth, height: lineHeight)

            if isContinuousSegment {
                rect.fill()
            } else {
                NSBezierPath(roundedRect: rect, xRadius: 1, yRadius: 1).fill()
            }
        }
    }

    private func drawFoldIndicator(at y: CGFloat, lineHeight: CGFloat, isFolded: Bool) {
        let symbolName = isFolded ? "chevron.right.circle.fill" : "chevron.down.circle.fill"
        let symbolSize = max(10, min(lineHeight * 0.8, 13))
        let laneWidth = foldLaneMaxX - foldLaneMinX
        let x = foldLaneMinX + max(0, (laneWidth - symbolSize) / 2)
        let iconY = y + (lineHeight - symbolSize) / 2

        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: symbolSize, weight: .medium)
            let configured = image.withSymbolConfiguration(config) ?? image
            guard let tinted = configured.copy() as? NSImage else { return }
            tinted.lockFocus()
            NSColor.tertiaryLabelColor.withAlphaComponent(0.95).set()
            NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
            tinted.unlockFocus()
            tinted.draw(in: NSRect(x: x, y: iconY, width: symbolSize, height: symbolSize))
        } else {
            let fallbackSize = max(5, min(lineHeight * 0.5, 10))
            let fallbackX = foldLaneMinX + max(0, (laneWidth - fallbackSize) / 2)
            let centerY = y + lineHeight / 2
            let color = NSColor.secondaryLabelColor.withAlphaComponent(0.7)
            color.setStroke()
            color.setFill()

            let path = NSBezierPath()
            if isFolded {
                path.move(to: NSPoint(x: fallbackX, y: centerY - fallbackSize / 2))
                path.line(to: NSPoint(x: fallbackX + fallbackSize, y: centerY))
                path.line(to: NSPoint(x: fallbackX, y: centerY + fallbackSize / 2))
                path.close()
                path.fill()
            } else {
                path.move(to: NSPoint(x: fallbackX, y: centerY - fallbackSize / 3))
                path.line(to: NSPoint(x: fallbackX + fallbackSize, y: centerY - fallbackSize / 3))
                path.line(to: NSPoint(x: fallbackX + fallbackSize / 2, y: centerY + fallbackSize / 2))
                path.close()
                path.stroke()
            }
        }
    }

    private func drawDiagnosticMark(_ mark: DiagnosticGutterMark, at y: CGFloat, lineHeight: CGFloat) {
        let iconSize: CGFloat = 8
        let x: CGFloat = 3
        let iconY = y + (lineHeight - iconSize) / 2

        let color: NSColor
        let symbol: String
        switch mark.severity {
        case .error:
            color = .systemRed
            symbol = "xmark.circle.fill"
        case .warning:
            color = .systemOrange
            symbol = "exclamationmark.triangle.fill"
        case .info, .hint:
            color = .systemBlue
            symbol = "info.circle.fill"
        }

        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: iconSize, weight: .regular)
            let configured = image.withSymbolConfiguration(config) ?? image
            guard let tinted = configured.copy() as? NSImage else { return }
            tinted.lockFocus()
            color.set()
            NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
            tinted.unlockFocus()
            tinted.draw(in: NSRect(x: x, y: iconY, width: iconSize, height: iconSize))
        }
    }

    // MARK: - Blame Annotations

    var blameGroupFirstLines: Set<Int> = []

    // MARK: - Click Handling

    // MARK: - Hover preview (breakpoint lane)
    //
    // Tracks the cursor only while it's inside the leading breakpoint
    // lane and updates `breakpointHoverLine` so drawAllMarksForLine can
    // paint a faint circle on the prospective row. Dim cue, no commitment
    // — clicking commits via the existing mouseDown path.

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = breakpointTrackingArea {
            removeTrackingArea(existing)
            breakpointTrackingArea = nil
        }
        guard allowsBreakpointInteraction else { return }
        // Lane is `0..<20` per dispatchGutterAction; mirror that here.
        let laneRect = NSRect(x: 0, y: 0, width: 20, height: bounds.height)
        let area = NSTrackingArea(
            rect: laneRect,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        breakpointTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard allowsBreakpointInteraction else { return }
        let point = convert(event.locationInWindow, from: nil)
        let line = findLineAtClickY(point.y)
        if line != breakpointHoverLine {
            breakpointHoverLine = line
            needsDisplay = true
        }
    }

    override func mouseExited(with _: NSEvent) {
        if breakpointHoverLine != nil {
            breakpointHoverLine = nil
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)

        guard gutterTextView != nil,
              gutterScrollView != nil else {
            super.mouseDown(with: event)
            return
        }

        let isBreakpointArea = allowsBreakpointInteraction && point.x >= 0 && point.x < 20
        let isDiagnosticArea = point.x >= 0 && point.x < leadingActionLaneWidth
        let isFoldArea = point.x >= foldLaneMinX && point.x < foldLaneMaxX

        guard isBreakpointArea || isDiagnosticArea || isFoldArea else {
            super.mouseDown(with: event)
            return
        }

        let clickY = point.y
        let lineNumber = findLineAtClickY(clickY)
        guard let lineNumber = lineNumber else { return }
        dispatchGutterAction(lineNumber: lineNumber, isBreakpointArea: isBreakpointArea, isDiagnosticArea: isDiagnosticArea, isFoldArea: isFoldArea)
    }

    private func dispatchGutterAction(lineNumber: Int, isBreakpointArea: Bool, isDiagnosticArea: Bool, isFoldArea: Bool) {
        let lineIdx = lineNumber - 1

        if isDiagnosticArea, let testItem = testLines[lineIdx] {
            onRunTest?(testItem)
        } else if isDiagnosticArea && diagnosticMarks[lineIdx] != nil {
            onDiagnosticTap?(lineNumber)
        } else if isFoldArea && foldableLines.contains(lineIdx) {
            onFoldToggle?(lineIdx)
        } else if isBreakpointArea {
            onBreakpointToggle?(lineNumber)
        }
    }

    private func findLineAtClickY(_ clickY: CGFloat) -> Int? {
        for hitRegion in visibleLineHitRegions where hitRegion.range.contains(clickY) {
            return hitRegion.lineNumber
        }
        return nil
    }

    private func updateBreakpointAccessibility() {
        let reason = breakpointSuppressionReason ?? "Breakpoints are available in this editor."
        setAccessibilityElement(true)
        setAccessibilityLabel(String(localized: "Editor gutter"))
        setAccessibilityHelp(reason)
    }
}
