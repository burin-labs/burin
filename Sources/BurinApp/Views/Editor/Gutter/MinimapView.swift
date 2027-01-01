//
//  MinimapView.swift
//  burin
//
//  Minimap code overview sidebar: renders a high-fidelity scaled-down view of
//  source code with actual character shapes, syntax-colored by token kind.
//  Includes a visible region indicator that can be dragged to scroll the editor.
//

import SwiftUI
import AppKit

struct MinimapView: View {
    let content: String
    /// UTF-16 offset of each line start in `content`.
    let lineStarts: [Int]
    let selections: [EditorSelection]
    let themeColors: ThemeColors
    let language: String
    let syntax: DocumentSyntax
    let visibleLineRange: ClosedRange<Int>
    let totalLines: Int
    let onScrollToLine: (Int) -> Void

    private let minimapWidth: CGFloat = 80
    private let lineHeight: CGFloat = 3.0
    private let charWidth: CGFloat = 1.4

    var body: some View {
        GeometryReader { geometry in
            let viewportHeight = geometry.size.height
            let contentHeight = CGFloat(totalLines) * lineHeight
            let scale = contentHeight > viewportHeight ? viewportHeight / contentHeight : 1.0
            let scaledLineHeight = lineHeight * scale
            let scaledCharWidth = charWidth * scale

            ZStack(alignment: .topLeading) {
                // The visible-region indicator is opaque, so it sits behind the
                // code; drawn on top it hid every line the editor shows.
                let visibleStart = CGFloat(max(visibleLineRange.lowerBound - 1, 0)) * scaledLineHeight
                let visibleHeight = max(CGFloat(visibleLineRange.count) * scaledLineHeight, 20)

                RoundedRectangle(cornerRadius: 2)
                    .fill(BurinColors.surfaceSelected)
                    .overlay(
                        RoundedRectangle(cornerRadius: 2)
                            .stroke(BurinColors.surfaceSubtle, lineWidth: 0.5)
                    )
                    .frame(width: minimapWidth, height: visibleHeight)
                    .offset(y: visibleStart)

                // High-fidelity minimap content rendered as tiny text
                MinimapCanvasView(
                    content: content,
                    lineStarts: lineStarts,
                    selections: selections,
                    language: language,
                    syntax: syntax,
                    themeColors: themeColors,
                    scaledLineHeight: scaledLineHeight,
                    scaledCharWidth: scaledCharWidth,
                    viewportHeight: viewportHeight
                )
            }
            .frame(width: minimapWidth, height: viewportHeight)
            .background(themeColors.editorBackground.opacity(0.5))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard scaledLineHeight > 0 else { return }
                        let targetLine = Int(value.location.y / scaledLineHeight) + 1
                        let clampedLine = max(1, min(targetLine, totalLines))
                        onScrollToLine(clampedLine)
                    }
            )
        }
        .frame(width: minimapWidth)
    }
}

// MARK: - High-fidelity minimap canvas

/// Bridges `MinimapNSView`. Scrolling re-evaluates this with nothing changed
/// but the viewport marker behind it, so an update redraws only what differs.
private struct MinimapCanvasView: NSViewRepresentable {
    let content: String
    let lineStarts: [Int]
    let selections: [EditorSelection]
    let language: String
    let syntax: DocumentSyntax
    let themeColors: ThemeColors
    let scaledLineHeight: CGFloat
    let scaledCharWidth: CGFloat
    let viewportHeight: CGFloat

    func makeNSView(context: Context) -> MinimapNSView {
        let view = MinimapNSView(syntax: syntax)
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        return view
    }

    func updateNSView(_ view: MinimapNSView, context: Context) {
        view.show(
            MinimapNSView.Source(
                content: content,
                language: language,
                scaledLineHeight: scaledLineHeight,
                scaledCharWidth: scaledCharWidth,
                viewportHeight: viewportHeight
            ),
            themeColors: themeColors
        )
        view.showSelections(selections, lineStarts: lineStarts)
    }
}

/// Everything the drawn minimap text depends on, ready to render off the main
/// thread. Each character is a tiny rectangle in its syntax color, producing a
/// high-fidelity zoomed-out view of the source code.
struct MinimapTextImage: Sendable {
    let content: String
    let lines: [NSRange]
    let spans: [SyntaxSpan]
    let fills: [TokenType: CGColor]
    let scaledLineHeight: CGFloat
    let scaledCharWidth: CGFloat
    let size: CGSize
    let backingScale: CGFloat
    let colorSpace: CGColorSpace

    /// The first `limit` lines of `text`, without their line breaks.
    static func lines(of text: NSString, limit: Int) -> [NSRange] {
        var lines: [NSRange] = []
        var lineStart = 0
        while lineStart < text.length, lines.count < limit {
            var contentsEnd = 0
            var lineEnd = 0
            text.getLineStart(nil, end: &lineEnd, contentsEnd: &contentsEnd, for: NSRange(location: lineStart, length: 0))
            lines.append(NSRange(location: lineStart, length: contentsEnd - lineStart))
            lineStart = lineEnd
        }
        return lines
    }

    func render() -> CGImage? {
        guard let ctx = CGContext(
            data: nil,
            width: Int((size.width * backingScale).rounded(.up)),
            height: Int((size.height * backingScale).rounded(.up)),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        // Top-left origin, one unit per point.
        ctx.translateBy(x: 0, y: CGFloat(ctx.height))
        ctx.scaleBy(x: backingScale, y: -backingScale)
        draw(in: ctx)
        return ctx.makeImage()
    }

    private func draw(in ctx: CGContext) {
        // Character height is slightly smaller than line height for spacing
        let charHeight = max(scaledLineHeight * 0.75, 0.5)
        let charWidth = max(scaledCharWidth * 0.8, 0.5)
        var units: [unichar] = []
        let text = content as NSString
        var spanIndex = 0
        // Neighbors usually share a color, so fill them in one call.
        var run: [CGRect] = []
        var runToken = TokenType.text
        func flush() {
            guard !run.isEmpty, let fill = fills[runToken] else { return }
            ctx.setFillColor(fill)
            ctx.fill(run)
            run.removeAll(keepingCapacity: true)
        }

        for (index, line) in lines.enumerated() {
            let y = CGFloat(index) * scaledLineHeight
            var x: CGFloat = 2
            units = [unichar](repeating: 0, count: line.length)
            text.getCharacters(&units, range: line)
            for (column, unit) in units.enumerated() {
                guard x < size.width - 1 else { break }
                // Space or tab: advance one cell, draw nothing.
                if unit == 0x20 || unit == 0x09 {
                    x += scaledCharWidth
                    continue
                }
                let offset = line.location + column
                while spanIndex < spans.count, NSMaxRange(spans[spanIndex].range) <= offset { spanIndex += 1 }
                let token = spanIndex < spans.count && spans[spanIndex].range.location <= offset
                    ? spans[spanIndex].token : .text
                if token != runToken {
                    flush()
                    runToken = token
                }
                run.append(CGRect(x: x, y: y, width: charWidth, height: charHeight))
                x += scaledCharWidth
            }
        }
        flush()
    }
}

/// Holds the rendered text as its layer's contents, so nothing around it can
/// make it draw again.
private final class MinimapTextView: NSView {
    private(set) var image: CGImage?
    private var scale: CGFloat = 2

    override var wantsUpdateLayer: Bool { true }

    func show(_ newImage: CGImage?, scale newScale: CGFloat) {
        wantsLayer = true
        image = newImage
        scale = newScale
        needsDisplay = true
    }

    override func updateLayer() {
        layer?.contentsScale = scale
        layer?.contents = image
    }

    /// Clicks belong to the minimap around it.
    override func hitTest(_: NSPoint) -> NSView? { nil }
}

/// The minimap's code picture. The text is rendered in the background once per
/// edit, theme or size change and kept in its own layer; caret moves repaint only the
/// selection bands under it, and scrolling repaints nothing. Colors come from
/// the document's own syntax tree, so the minimap agrees with the editor and
/// reuses its work.
final class MinimapNSView: NSView {
    struct Source: Equatable {
        var content = ""
        var language = ""
        var scaledLineHeight: CGFloat = 3.0
        var scaledCharWidth: CGFloat = 1.4
        var viewportHeight: CGFloat = 0

        var maxVisibleLine: Int {
            scaledLineHeight > 0 ? Int(viewportHeight / scaledLineHeight) + 1 : Int.max
        }
    }

    /// What the picture in `textView` shows, or will once rendering finishes.
    private struct Request: Equatable {
        let source: Source
        let fills: [TokenType: CGColor]
        let size: CGSize
        let backingScale: CGFloat
        let colorSpace: CGColorSpace
    }

    private var source = Source()
    private var themeColors: ThemeColors?
    private var selections: [EditorSelection] = []
    private var lineStarts: [Int] = [0]
    private var requested: Request?
    private var isRendering = false
    private let textView = MinimapTextView()
    private let syntax: DocumentSyntax

    /// The picture on screen; nil until the first render finishes.
    var textImage: CGImage? { textView.image }

    init(syntax: DocumentSyntax) {
        self.syntax = syntax
        super.init(frame: .zero)
        textView.autoresizingMask = [.width, .height]
        addSubview(textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }

    func show(_ newSource: Source, themeColors: ThemeColors) {
        if newSource.scaledLineHeight != source.scaledLineHeight { needsDisplay = true }
        source = newSource
        self.themeColors = themeColors
        renderIfNeeded()
    }

    func showSelections(_ newSelections: [EditorSelection], lineStarts newLineStarts: [Int]) {
        guard selections != newSelections || lineStarts != newLineStarts else { return }
        selections = newSelections
        lineStarts = newLineStarts
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
        renderIfNeeded()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        renderIfNeeded()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        renderIfNeeded()
    }

    // MARK: - Text picture

    private func renderIfNeeded() {
        guard let request = currentRequest(), request != requested else { return }
        requested = request
        // While one render runs, only the newest request waits behind it.
        if !isRendering { startRender() }
    }

    private func currentRequest() -> Request? {
        guard let themeColors, bounds.width > 0, bounds.height > 0 else { return nil }
        var fills: [TokenType: CGColor] = [:]
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for token in TokenType.allCases {
                fills[token] = minimapColor(for: token, colors: themeColors).cgColor
            }
        }
        return Request(
            source: source,
            fills: fills,
            size: bounds.size,
            backingScale: window?.backingScaleFactor ?? 2,
            colorSpace: window?.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        )
    }

    private func startRender() {
        guard let request = requested else { return }
        isRendering = true
        Task { [weak self, syntax] in
            let source = request.source
            let lines = MinimapTextImage.lines(of: source.content as NSString, limit: source.maxVisibleLine)
            let end = lines.last.map(NSMaxRange) ?? 0
            let spans = await syntax.spans(for: source.content, language: source.language, in: NSRange(location: 0, length: end))
            guard let spans else {
                // The text has changed since. The old picture stays meanwhile.
                try? await Task.sleep(for: .milliseconds(200))
                self?.isRendering = false
                self?.requested = nil
                self?.renderIfNeeded()
                return
            }
            guard let image = self?.textPicture(for: request, lines: lines, spans: spans) else { return }
            let rendered = await Task.detached(priority: .userInitiated) { image.render() }.value
            self?.finishRender(rendered, for: request)
        }
    }

    private func textPicture(for request: Request, lines: [NSRange], spans: [SyntaxSpan]) -> MinimapTextImage {
        let source = request.source
        return MinimapTextImage(
            content: source.content,
            lines: lines,
            spans: spans,
            fills: request.fills,
            scaledLineHeight: source.scaledLineHeight,
            scaledCharWidth: source.scaledCharWidth,
            size: request.size,
            backingScale: request.backingScale,
            colorSpace: request.colorSpace
        )
    }

    private func finishRender(_ image: CGImage?, for request: Request) {
        isRendering = false
        textView.show(image, scale: request.backingScale)
        if request != requested { startRender() }
    }

    /// Syntax roles in their editor hue; uncolored roles in a faint foreground
    /// so structure, not identifiers, stands out at this scale.
    private func minimapColor(for token: TokenType, colors: ThemeColors) -> NSColor {
        switch token {
        case .keyword, .type, .function, .constant, .string, .number, .comment:
            return token.color(in: colors).withAlphaComponent(0.85)
        case .variable, .operator, .punctuation, .text:
            return swuiColorToNSColor(colors.editorForeground).withAlphaComponent(0.5 * 0.85)
        }
    }

    // MARK: - Selection bands

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let selectedLines = selectionLineIndices()
        guard !selectedLines.isEmpty else { return }

        ctx.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.32).cgColor)
        for lineIndex in selectedLines {
            let y = CGFloat(lineIndex) * source.scaledLineHeight
            ctx.fill(CGRect(x: 0, y: y, width: bounds.width, height: max(source.scaledLineHeight, 1)))
        }
    }

    private func selectionLineIndices() -> [Int] {
        let text = source.content as NSString
        // The empty line after a final newline has no row in the picture.
        let rows = lineStarts.last == text.length ? lineStarts.count - 1 : lineStarts.count
        let maxLineCount = min(source.maxVisibleLine, rows)
        guard !selections.isEmpty, text.length > 0, maxLineCount > 0 else { return [] }
        var selectedLines: Set<Int> = []

        for selection in selections.prefix(NativeEditorSelectionEngine.maximumSelectionCount) {
            let location = min(max(0, selection.location), text.length)
            let endLocation = selection.length > 0
                ? min(max(location, selection.location + selection.length - 1), text.length)
                : location
            let startLine = NativeEditorSelectionEngine.lineColumn(at: location, in: text, lineStarts: lineStarts).line
            let endLine = NativeEditorSelectionEngine.lineColumn(at: endLocation, in: text, lineStarts: lineStarts).line
            guard startLine < maxLineCount else { continue }
            for line in startLine...min(endLine, maxLineCount - 1) {
                selectedLines.insert(line)
            }
        }

        return selectedLines.sorted()
    }
}
