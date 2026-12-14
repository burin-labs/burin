//
//  RemoteCursorOverlay.swift
//  BurinApp
//
//  CALayer-backed NSView that paints remote-peer carets on top of the
//  NSTextView. Lives as a subview of the text view so it scrolls with
//  the document and resizes with the container. The coordinator
//  publishes peer awareness updates via setRemoteCursors(_:) and the
//  view computes glyph rects from the parent's NSLayoutManager.
//

import AppKit

/// One remote peer's last-known cursor + selection position.
struct RemoteCursorState: Equatable {
    let peerId: String
    let name: String
    let color: NSColor
    /// 1-based line, 0-based column. Matches what AgentFollowState and the
    /// relay produce; the overlay converts to glyph rects via the layout
    /// manager.
    var line: Int
    var col: Int
    var selectionAnchor: Int?
    var selectionHead: Int?
    var lastUpdated: Date
}

/// Bundle of layout state shared by the caret/selection painters.
/// Packaged so the helper methods stay under the SwiftLint
/// function_parameter_count ceiling and the call site stays readable.
private struct OverlayLayoutContext {
    let textStorage: NSString
    let layoutManager: NSLayoutManager
    let textContainer: NSTextContainer
    let containerOrigin: NSPoint
    let fallbackFont: NSFont
}

final class RemoteCursorOverlay: NSView {

    /// Stale-cursor TTL. A peer that disconnects without sending
    /// `peer_left` would otherwise leave its caret painted forever.
    static let staleThreshold: TimeInterval = 30

    private var cursors: [String: RemoteCursorState] = [:]
    private weak var textView: NSTextView?
    private static let nameLabelFont = NSFont.systemFont(ofSize: 10, weight: .semibold)
    private static let caretWidth: CGFloat = 1.5
    private static let labelPaddingX: CGFloat = 4
    private static let labelPaddingY: CGFloat = 1
    private static let labelGapAboveCaret: CGFloat = 1

    init(textView: NSTextView) {
        self.textView = textView
        super.init(frame: textView.bounds)
        self.wantsLayer = true
        self.autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not implemented") }

    override var isFlipped: Bool { true }

    /// Pass all hit tests through. The overlay must not steal clicks
    /// from the text view.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Replace the cursor map and trigger a redraw. The pruner has
    /// already removed stale entries by this point.
    func setRemoteCursors(_ cursors: [String: RemoteCursorState]) {
        self.cursors = cursors
        self.needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let textView,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer else { return }

        let context = OverlayLayoutContext(
            textStorage: textView.string as NSString,
            layoutManager: layoutManager,
            textContainer: textContainer,
            containerOrigin: textView.textContainerOrigin,
            fallbackFont: textView.font ?? .monospacedSystemFont(ofSize: 12, weight: .regular)
        )

        for cursor in cursors.values {
            guard let caretRect = caretRect(line: cursor.line, col: cursor.col, context: context) else {
                continue
            }
            paintSelection(cursor: cursor, context: context)
            cursor.color.setFill()
            caretRect.fill()
            drawNameLabel(cursor.name, color: cursor.color, anchoredAbove: caretRect)
        }
    }

    private func caretRect(line: Int, col: Int, context: OverlayLayoutContext) -> NSRect? {
        guard let charLocation = utf16Offset(line: line, col: col, in: context.textStorage) else {
            return nil
        }
        let safeLocation = min(charLocation, context.textStorage.length)
        let glyphRange = context.layoutManager.glyphRange(
            forCharacterRange: NSRange(location: safeLocation, length: 0),
            actualCharacterRange: nil
        )
        let glyphRect = context.layoutManager.boundingRect(
            forGlyphRange: glyphRange.length > 0 ? glyphRange : NSRange(location: glyphRange.location, length: 0),
            in: context.textContainer
        )
        // boundingRect for a zero-length glyph range returns the line
        // fragment; carry that height through but force the caret to
        // 1.5pt wide.
        let height = glyphRect.height > 0
            ? glyphRect.height
            : context.layoutManager.defaultLineHeight(for: context.fallbackFont)
        return NSRect(
            x: glyphRect.origin.x + context.containerOrigin.x,
            y: glyphRect.origin.y + context.containerOrigin.y,
            width: Self.caretWidth,
            height: height
        )
    }

    private func paintSelection(cursor: RemoteCursorState, context: OverlayLayoutContext) {
        guard let anchor = cursor.selectionAnchor,
              let head = cursor.selectionHead,
              anchor != head else { return }
        let lower = min(anchor, head)
        let upper = max(anchor, head)
        let safeLower = max(0, min(lower, context.textStorage.length))
        let safeUpper = max(safeLower, min(upper, context.textStorage.length))
        let glyphRange = context.layoutManager.glyphRange(
            forCharacterRange: NSRange(location: safeLower, length: safeUpper - safeLower),
            actualCharacterRange: nil
        )
        cursor.color.withAlphaComponent(0.18).setFill()
        context.layoutManager.enumerateEnclosingRects(
            forGlyphRange: glyphRange,
            withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
            in: context.textContainer
        ) { rect, _ in
            let translated = NSRect(
                x: rect.origin.x + context.containerOrigin.x,
                y: rect.origin.y + context.containerOrigin.y,
                width: rect.width,
                height: rect.height
            )
            translated.fill()
        }
    }

    private func drawNameLabel(_ name: String, color: NSColor, anchoredAbove caretRect: NSRect) {
        guard !name.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: Self.nameLabelFont,
            .foregroundColor: NSColor.white
        ]
        let attributed = NSAttributedString(string: name, attributes: attributes)
        let textSize = attributed.size()
        let backgroundRect = NSRect(
            x: caretRect.origin.x,
            y: max(0, caretRect.origin.y - textSize.height - (Self.labelPaddingY * 2) - Self.labelGapAboveCaret),
            width: textSize.width + (Self.labelPaddingX * 2),
            height: textSize.height + (Self.labelPaddingY * 2)
        )

        let path = NSBezierPath(roundedRect: backgroundRect, xRadius: 2, yRadius: 2)
        color.setFill()
        path.fill()

        attributed.draw(at: NSPoint(
            x: backgroundRect.origin.x + Self.labelPaddingX,
            y: backgroundRect.origin.y + Self.labelPaddingY
        ))
    }

    // MARK: - Helpers

    /// Resolve a (1-based line, 0-based column) into a UTF-16 character
    /// offset in the NSString. Both clamped to the string bounds; an
    /// out-of-range line returns nil so the overlay simply hides that
    /// peer until they move back into view.
    private func utf16Offset(line: Int, col: Int, in textStorage: NSString) -> Int? {
        guard line >= 1 else { return nil }
        var currentLine = 1
        var location = 0
        while location < textStorage.length {
            let lineRange = textStorage.lineRange(for: NSRange(location: location, length: 0))
            if currentLine == line {
                let lineLength = lineRange.length
                let lineContent = textStorage.substring(with: lineRange) as NSString
                // Strip a trailing newline so col can land at end-of-line.
                let trimmedLength: Int
                if lineLength > 0,
                   lineContent.character(at: lineLength - 1) == 0x0A {
                    trimmedLength = lineLength - 1
                } else {
                    trimmedLength = lineLength
                }
                let clampedCol = max(0, min(col, trimmedLength))
                return lineRange.location + clampedCol
            }
            location = NSMaxRange(lineRange)
            currentLine += 1
        }
        return currentLine == line ? textStorage.length : nil
    }
}
