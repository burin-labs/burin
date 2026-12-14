// CanvasNSView+Drawing.swift
// burin
//
// Core drawing: dot grid, shapes, arrows, freehand stroke, selection handles.
//

import AppKit
import CanvasCore

private struct StrokeStyle {
    let color: NSColor
    let lineWidth: CGFloat
    let isDark: Bool
}

extension CanvasNSView {

    override func draw(_ dirtyRect: NSRect) {
        CanvasFramePacingRecorder.shared.measure {
            drawCanvas(dirtyRect)
        }
    }

    private func drawCanvas(_: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        let isDark = isDarkMode

        // Board background
        let bg: NSColor = isDark
            ? NSColor(red: 0.12, green: 0.14, blue: 0.12, alpha: 1)
            : NSColor(red: 0.98, green: 0.98, blue: 0.97, alpha: 1)
        bg.setFill()
        NSBezierPath(rect: bounds).fill()

        // Dot grid
        drawGrid(ctx: ctx, isDark: isDark)

        guard let vm = viewModelRef else { return }

        // Apply canvas transform
        ctx.saveGState()
        ctx.translateBy(x: panOffset.x, y: panOffset.y)
        ctx.scaleBy(x: zoomScale, y: zoomScale)

        // Draw elements sorted by zIndex
        let elements = vm.document.visibleElements.sorted { $0.zIndex.value < $1.zIndex.value }
        for el in elements {
            drawElement(el, ctx: ctx, isDark: isDark, selected: vm.selectedIds.contains(el.id.stringKey))
        }

        drawCommentPins(vm.document.visibleComments, ctx: ctx, isDark: isDark)

        // Draw freehand stroke or shape preview
        switch interactionState {
        case .drawing(let pts) where pts.count > 1:
            drawFreehandStroke(pts, ctx: ctx, isDark: isDark)
        case .placingShape(let kind, let start, let current):
            let frame = CGRect(
                x: min(start.x, current.x), y: min(start.y, current.y),
                width: abs(current.x - start.x), height: abs(current.y - start.y)
            )
            let style = StrokeStyle(color: vm.activeColor.nsColor, lineWidth: 2, isDark: isDark)
            drawShapeOutline(kind: kind, frame: frame, style: style, ctx: ctx)
        default:
            break
        }

        ctx.restoreGState()
    }

    // MARK: - Grid

    private func drawGrid(ctx: CGContext, isDark: Bool) {
        let gridColor: NSColor = isDark
            ? NSColor(red: 1, green: 1, blue: 1, alpha: 0.06)
            : NSColor(red: 0, green: 0, blue: 0, alpha: 0.08)

        let spacing: CGFloat = 20 * zoomScale
        let offsetX = panOffset.x.truncatingRemainder(dividingBy: spacing)
        let offsetY = panOffset.y.truncatingRemainder(dividingBy: spacing)
        let dotSize: CGFloat = 1.5

        ctx.setFillColor(gridColor.cgColor)
        var x = offsetX
        while x < bounds.width {
            var y = offsetY
            while y < bounds.height {
                ctx.fillEllipse(in: CGRect(
                    x: x - dotSize / 2, y: y - dotSize / 2,
                    width: dotSize, height: dotSize
                ))
                y += spacing
            }
            x += spacing
        }
    }

    // MARK: - Elements

    private func drawElement(_ el: CanvasElement, ctx: CGContext, isDark: Bool, selected: Bool) {
        let color = nsColor(from: el.strokeColor.value, isDark: isDark)
        let style = StrokeStyle(color: color, lineWidth: CGFloat(el.strokeWidth.value), isDark: isDark)
        let frame = CGRect(x: el.x.value, y: el.y.value, width: el.width.value, height: el.height.value)

        switch el.kind.value {
        case "arrow":
            drawArrow(el, style: style, ctx: ctx, selected: selected)
        case "text":
            drawTextElement(el, color: color, ctx: ctx, selected: selected)
        case "shape":
            let kind = ShapeKind(rawValue: el.shapeKind.value) ?? .rectangle
            drawShapeOutline(kind: kind, frame: frame, style: style, ctx: ctx)
            if !el.label.value.isEmpty {
                drawLabel(el.label.value, frame: frame, color: color, ctx: ctx)
            }
        default:
            drawShapeOutline(kind: .rectangle, frame: frame, style: style, ctx: ctx)
        }

        if selected {
            drawSelectionHandles(frame: frame, ctx: ctx)
        }
    }

    private func drawShapeOutline(kind: ShapeKind, frame: CGRect, style: StrokeStyle, ctx: CGContext) {
        let (color, lineWidth, isDark) = (style.color, style.lineWidth, style.isDark)
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(lineWidth / zoomScale)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        if isDark {
            // Chalk look: slight dash
            ctx.setLineDash(phase: 0, lengths: [8, 2])
        } else {
            ctx.setLineDash(phase: 0, lengths: [])
        }

        switch kind {
        case .circle, .ellipse:
            ctx.strokeEllipse(in: frame)
        case .square, .rectangle:
            ctx.stroke(frame)
        case .triangle:
            let path = CGMutablePath()
            path.move(to: CGPoint(x: frame.midX, y: frame.minY))
            path.addLine(to: CGPoint(x: frame.maxX, y: frame.maxY))
            path.addLine(to: CGPoint(x: frame.minX, y: frame.maxY))
            path.closeSubpath()
            ctx.addPath(path)
            ctx.strokePath()
        case .diamond:
            let path = CGMutablePath()
            path.move(to: CGPoint(x: frame.midX, y: frame.minY))
            path.addLine(to: CGPoint(x: frame.maxX, y: frame.midY))
            path.addLine(to: CGPoint(x: frame.midX, y: frame.maxY))
            path.addLine(to: CGPoint(x: frame.minX, y: frame.midY))
            path.closeSubpath()
            ctx.addPath(path)
            ctx.strokePath()
        case .cylinder:
            let rx = frame.width / 2
            let ry = frame.height * 0.15
            let topCenter = CGPoint(x: frame.midX, y: frame.minY + ry)
            let botCenter = CGPoint(x: frame.midX, y: frame.maxY - ry)
            // Top ellipse
            ctx.strokeEllipse(in: CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: ry * 2))
            // Bottom ellipse
            ctx.strokeEllipse(in: CGRect(x: frame.minX, y: frame.maxY - ry * 2, width: frame.width, height: ry * 2))
            // Sides
            ctx.move(to: CGPoint(x: frame.minX, y: topCenter.y))
            ctx.addLine(to: CGPoint(x: frame.minX, y: botCenter.y))
            ctx.move(to: CGPoint(x: frame.maxX, y: topCenter.y))
            ctx.addLine(to: CGPoint(x: frame.maxX, y: botCenter.y))
            ctx.strokePath()
            _ = rx // suppress warning
        case .stickyNote:
            let cornerRadius: CGFloat = 4
            let path = CGPath(roundedRect: frame, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
            ctx.setFillColor(color.withAlphaComponent(0.1).cgColor)
            ctx.addPath(path)
            ctx.fillPath()
            ctx.addPath(path)
            ctx.strokePath()
        }

        // Reset dash
        ctx.setLineDash(phase: 0, lengths: [])
    }

    private func drawArrow(_ el: CanvasElement, style: StrokeStyle, ctx: CGContext, selected: Bool) {
        let start = CGPoint(x: el.x.value, y: el.y.value)
        let end = CGPoint(x: el.width.value, y: el.height.value)
        let (color, lineWidth) = (style.color, style.lineWidth)

        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(lineWidth / zoomScale)
        ctx.setLineCap(.round)

        if style.isDark { ctx.setLineDash(phase: 0, lengths: [8, 2]) }
        ctx.move(to: start)
        ctx.addLine(to: end)
        ctx.strokePath()
        ctx.setLineDash(phase: 0, lengths: [])

        let dx = end.x - start.x
        let dy = end.y - start.y
        let len = sqrt(dx * dx + dy * dy)
        guard len > 1 else { return }
        let ux = dx / len
        let uy = dy / len
        let headLen: CGFloat = 12 / zoomScale
        let headAngle: CGFloat = 0.4

        let path = CGMutablePath()
        path.move(to: end)
        path.addLine(to: CGPoint(
            x: end.x - headLen * (ux * cos(headAngle) - uy * sin(headAngle)),
            y: end.y - headLen * (uy * cos(headAngle) + ux * sin(headAngle))
        ))
        path.move(to: end)
        path.addLine(to: CGPoint(
            x: end.x - headLen * (ux * cos(headAngle) + uy * sin(headAngle)),
            y: end.y - headLen * (uy * cos(headAngle) - ux * sin(headAngle))
        ))
        ctx.addPath(path)
        ctx.strokePath()

        if !el.label.value.isEmpty {
            let mid = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
            let labelFrame = CGRect(x: mid.x - 60, y: mid.y - 10, width: 120, height: 20)
            drawLabel(el.label.value, frame: labelFrame, color: color, ctx: ctx)
        }

        if selected {
            let frame = CGRect(
                x: min(start.x, end.x) - 5, y: min(start.y, end.y) - 5,
                width: abs(end.x - start.x) + 10, height: abs(end.y - start.y) + 10
            )
            drawSelectionHandles(frame: frame, ctx: ctx)
        }
    }

    private func drawTextElement(_ el: CanvasElement, color: NSColor, ctx: CGContext, selected: Bool) {
        let frame = CGRect(x: el.x.value, y: el.y.value, width: el.width.value, height: el.height.value)
        drawLabel(el.label.value, frame: frame, color: color, ctx: ctx)
        if selected {
            ctx.setStrokeColor(NSColor.systemBlue.withAlphaComponent(0.5).cgColor)
            ctx.setLineWidth(1 / zoomScale)
            ctx.stroke(frame.insetBy(dx: -2, dy: -2))
        }
    }

    private func drawLabel(_ text: String, frame: CGRect, color: NSColor, ctx: CGContext) {
        let fontSize = max(10, min(16, frame.height * 0.4)) / zoomScale
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize),
            .foregroundColor: color
        ]
        let ns = text as NSString
        ns.draw(in: frame, withAttributes: attrs)
    }

    private func drawSelectionHandles(frame: CGRect, ctx: CGContext) {
        ctx.setStrokeColor(NSColor.systemBlue.cgColor)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.setLineWidth(1.5 / zoomScale)

        // Dashed selection border
        ctx.setLineDash(phase: 0, lengths: [6 / zoomScale, 3 / zoomScale])
        ctx.stroke(frame.insetBy(dx: -2, dy: -2))
        ctx.setLineDash(phase: 0, lengths: [])

        // Corner handles
        let hSize: CGFloat = 6 / zoomScale
        let corners = [
            CGPoint(x: frame.minX, y: frame.minY),
            CGPoint(x: frame.maxX, y: frame.minY),
            CGPoint(x: frame.maxX, y: frame.maxY),
            CGPoint(x: frame.minX, y: frame.maxY)
        ]
        for c in corners {
            let hr = CGRect(x: c.x - hSize / 2, y: c.y - hSize / 2, width: hSize, height: hSize)
            ctx.fillEllipse(in: hr)
            ctx.strokeEllipse(in: hr)
        }
    }

    // MARK: - Comments

    private func drawCommentPins(_ comments: [CanvasComment], ctx: CGContext, isDark: Bool) {
        for comment in comments {
            let center = CGPoint(x: comment.anchor.x, y: comment.anchor.y)
            let radius: CGFloat = 8 / zoomScale
            let alpha: CGFloat = comment.isResolved ? 0.45 : 1
            let fill = comment.isResolved
                ? NSColor.systemGray.withAlphaComponent(alpha)
                : NSColor.systemYellow.withAlphaComponent(alpha)
            let stroke = isDark
                ? NSColor.black.withAlphaComponent(0.7)
                : NSColor.white.withAlphaComponent(0.95)
            let bubble = CGRect(
                x: center.x - radius,
                y: center.y - radius,
                width: radius * 2,
                height: radius * 2
            )

            ctx.setFillColor(fill.cgColor)
            ctx.fillEllipse(in: bubble)
            ctx.setStrokeColor(stroke.cgColor)
            ctx.setLineWidth(2 / zoomScale)
            ctx.strokeEllipse(in: bubble)

            let tail = CGMutablePath()
            tail.move(to: CGPoint(x: center.x - radius * 0.35, y: center.y + radius * 0.65))
            tail.addLine(to: CGPoint(x: center.x - radius * 0.85, y: center.y + radius * 1.45))
            tail.addLine(to: CGPoint(x: center.x + radius * 0.25, y: center.y + radius * 0.85))
            tail.closeSubpath()
            ctx.addPath(tail)
            ctx.setFillColor(fill.cgColor)
            ctx.fillPath()
        }
    }

    // MARK: - Freehand stroke

    private func drawFreehandStroke(_ points: [CGPoint], ctx: CGContext, isDark: Bool) {
        guard points.count > 1, let vm = viewModelRef else { return }
        let color = vm.activeColor.isDarkMode(isDark).withAlphaComponent(0.9)
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(2.5 / zoomScale)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        if isDark {
            // Chalk: dashed
            ctx.setLineDash(phase: 0, lengths: [6, 1.5])
        }

        ctx.move(to: points[0])
        for pt in points.dropFirst() {
            ctx.addLine(to: pt)
        }
        ctx.strokePath()
        ctx.setLineDash(phase: 0, lengths: [])
    }

    // MARK: - Color helper

    private func nsColor(from name: String, isDark: Bool) -> NSColor {
        let c = CanvasColor(rawValue: name) ?? .black
        return isDark ? c.darkNSColor : c.nsColor
    }
}

extension CanvasColor {
    func isDarkMode(_ dark: Bool) -> NSColor { dark ? darkNSColor : nsColor }
}
