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
    let selections: [EditorSelection]
    let themeColors: ThemeColors
    let language: String
    let highlighter: MultiLanguageHighlighter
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
                    selections: selections,
                    language: language,
                    highlighter: highlighter,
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

/// Renders each character of the source code as a tiny colored rectangle,
/// producing a VS Code / Zed-style high-fidelity minimap. Uses CoreGraphics
/// directly for maximum rendering performance.
private struct MinimapCanvasView: NSViewRepresentable {
    let content: String
    let selections: [EditorSelection]
    let language: String
    let highlighter: MultiLanguageHighlighter
    let themeColors: ThemeColors
    let scaledLineHeight: CGFloat
    let scaledCharWidth: CGFloat
    let viewportHeight: CGFloat

    func makeNSView(context: Context) -> MinimapNSView {
        let view = MinimapNSView(highlighter: highlighter)
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        return view
    }

    func updateNSView(_ view: MinimapNSView, context: Context) {
        view.content = content
        view.selections = selections
        view.language = language
        view.themeColors = themeColors
        view.scaledLineHeight = scaledLineHeight
        view.scaledCharWidth = scaledCharWidth
        view.viewportHeight = viewportHeight
        view.needsDisplay = true
    }
}

/// NSView that draws the minimap via CoreGraphics for performance.
/// Each character is a tiny rectangle in its syntax color, producing a
/// high-fidelity zoomed-out view of the source code. Colors come from the
/// editor's own highlighter, so the minimap agrees with the editor and reuses
/// its parse tree and resolved spans.
final class MinimapNSView: NSView {
    var content: String = ""
    var selections: [EditorSelection] = []
    var language: String = ""
    var themeColors: ThemeColors?
    var scaledLineHeight: CGFloat = 3.0
    var scaledCharWidth: CGFloat = 1.4
    var viewportHeight: CGFloat = 0

    private let highlighter: MultiLanguageHighlighter

    init(highlighter: MultiLanguageHighlighter) {
        self.highlighter = highlighter
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext,
              let colors = themeColors else { return }

        let text = content as NSString
        let maxVisibleLine = scaledLineHeight > 0 ? Int(viewportHeight / scaledLineHeight) + 1 : Int.max
        var lines: [NSRange] = []
        var lineStart = 0
        while lineStart < text.length, lines.count < maxVisibleLine {
            var contentsEnd = 0
            var lineEnd = 0
            text.getLineStart(nil, end: &lineEnd, contentsEnd: &contentsEnd, for: NSRange(location: lineStart, length: 0))
            lines.append(NSRange(location: lineStart, length: contentsEnd - lineStart))
            lineStart = lineEnd
        }
        guard let last = lines.last else { return }

        // Character height is slightly smaller than line height for spacing
        let charHeight = max(scaledLineHeight * 0.75, 0.5)
        drawSelectionMarkers(ctx: ctx, content: text, lineCount: lines.count)

        let spans = highlighter.spans(for: content, language: language, in: NSRange(location: 0, length: NSMaxRange(last)))
        var spanIndex = 0
        var fillColors: [TokenType: CGColor] = [:]
        func fill(for token: TokenType) -> CGColor {
            if let cached = fillColors[token] { return cached }
            let color = minimapColor(for: token, colors: colors).cgColor
            fillColors[token] = color
            return color
        }

        for (index, line) in lines.enumerated() {
            let y = CGFloat(index) * scaledLineHeight
            var x: CGFloat = 2
            for offset in line.location..<NSMaxRange(line) {
                guard x < bounds.width - 1 else { break }
                let unit = text.character(at: offset)
                // Space or tab: advance one cell, draw nothing.
                if unit == 0x20 || unit == 0x09 {
                    x += scaledCharWidth
                    continue
                }
                while spanIndex < spans.count, NSMaxRange(spans[spanIndex].range) <= offset { spanIndex += 1 }
                let token = spanIndex < spans.count && spans[spanIndex].range.location <= offset
                    ? spans[spanIndex].token : .text
                ctx.setFillColor(fill(for: token))
                ctx.fill(CGRect(x: x, y: y, width: max(scaledCharWidth * 0.8, 0.5), height: charHeight))
                x += scaledCharWidth
            }
        }
    }

    /// Syntax roles in their editor hue; uncolored roles in a faint foreground
    /// so structure, not identifiers, stands out at this scale.
    private func minimapColor(for token: TokenType, colors: ThemeColors) -> NSColor {
        switch token {
        case .keyword, .type, .function, .constant, .string, .number, .comment:
            return highlighter.colorForTokenType(token, colors: colors).withAlphaComponent(0.85)
        case .variable, .operator, .punctuation, .text:
            return swuiColorToNSColor(colors.editorForeground).withAlphaComponent(0.5 * 0.85)
        }
    }

    private func drawSelectionMarkers(ctx: CGContext, content: NSString, lineCount: Int) {
        guard !selections.isEmpty, content.length > 0 else { return }
        let selectedLines = selectionLineIndices(in: content, maxLineCount: lineCount)
        guard !selectedLines.isEmpty else { return }

        ctx.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.32).cgColor)
        for lineIndex in selectedLines {
            let y = CGFloat(lineIndex) * scaledLineHeight
            ctx.fill(CGRect(x: 0, y: y, width: bounds.width, height: max(scaledLineHeight, 1)))
        }
    }

    private func selectionLineIndices(in content: NSString, maxLineCount: Int) -> [Int] {
        guard maxLineCount > 0 else { return [] }
        let starts = NativeEditorSelectionEngine.lineStarts(in: content)
        var selectedLines: Set<Int> = []

        for selection in selections.prefix(NativeEditorSelectionEngine.maximumSelectionCount) {
            let location = min(max(0, selection.location), content.length)
            let endLocation = selection.length > 0
                ? min(max(location, selection.location + selection.length - 1), content.length)
                : location
            let startLine = NativeEditorSelectionEngine.lineColumn(at: location, in: content, lineStarts: starts).line
            let endLine = NativeEditorSelectionEngine.lineColumn(at: endLocation, in: content, lineStarts: starts).line
            guard startLine < maxLineCount else { continue }
            for line in startLine...min(endLine, maxLineCount - 1) {
                selectedLines.insert(line)
            }
        }

        return selectedLines.sorted()
    }

}
