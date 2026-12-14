//
//  LineNumberRulerView+Drawing.swift
//  burin
//
//  Drawing helpers and blame annotations for GutterView.
//

import AppKit

extension GutterView {

    // MARK: - Breakpoint & Execution Line Drawing

    private func gutterGlyphCenterY(at y: CGFloat, lineHeight: CGFloat) -> CGFloat {
        y + lineHeight / 2
    }

    func drawBreakpointMark(at y: CGFloat, lineHeight: CGFloat, verified: Bool) {
        let radius: CGFloat = 4
        let x: CGFloat = 5
        let centerY = gutterGlyphCenterY(at: y, lineHeight: lineHeight)

        // Use NSBezierPath(ovalIn:) — coordinate-system aware in flipped views,
        // unlike appendArc which can drift by half a pixel under flip.
        let rect = NSRect(
            x: x - radius,
            y: centerY - radius,
            width: radius * 2,
            height: radius * 2
        )
        let path = NSBezierPath(ovalIn: rect)

        if verified {
            NSColor.systemRed.setFill()
            path.fill()
        } else {
            NSColor.systemRed.withAlphaComponent(0.3).setFill()
            path.fill()
            NSColor.systemRed.setStroke()
            path.lineWidth = 1
            path.stroke()
        }
    }

    /// Faint preview circle shown on the line currently under the cursor
    /// in the breakpoint lane. Mirrors the real breakpoint's geometry but
    /// at low opacity, so the click target is discoverable without
    /// committing to the breakpoint until the user clicks.
    func drawBreakpointPreview(at y: CGFloat, lineHeight: CGFloat) {
        let radius: CGFloat = 4
        let x: CGFloat = 5
        let centerY = gutterGlyphCenterY(at: y, lineHeight: lineHeight)
        let rect = NSRect(
            x: x - radius,
            y: centerY - radius,
            width: radius * 2,
            height: radius * 2
        )
        NSColor.systemRed.withAlphaComponent(0.22).setFill()
        NSBezierPath(ovalIn: rect).fill()
    }

    func drawExecutionLineMark(at y: CGFloat, lineHeight: CGFloat) {
        let x: CGFloat = 4
        let centerY = gutterGlyphCenterY(at: y, lineHeight: lineHeight)
        let size: CGFloat = 5

        let path = NSBezierPath()
        path.move(to: NSPoint(x: x, y: centerY - size))
        path.line(to: NSPoint(x: x + size * 1.5, y: centerY))
        path.line(to: NSPoint(x: x, y: centerY + size))
        path.close()

        NSColor.systemYellow.setFill()
        path.fill()
        NSColor.systemYellow.withAlphaComponent(0.6).setStroke()
        path.lineWidth = 0.5
        path.stroke()

        // Gutter-side highlight band. The matching editor-side band is
        // painted by NativeEditorDocumentView so the row appears continuous
        // across both panes.
        let highlightRect = NSRect(x: 0, y: y, width: bounds.width, height: lineHeight)
        NSColor.systemYellow.withAlphaComponent(0.10).setFill()
        highlightRect.fill()
    }

}
