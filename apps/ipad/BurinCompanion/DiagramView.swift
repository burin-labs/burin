import BurinCompanionKit
import SwiftUI

/// The page redrawn from what the recognizer read: crisp shapes, straight
/// connectors, and typeset labels, in the ink's own coordinates. Ink that
/// was not recognized shows faintly, so the person sees what the agent
/// would miss. The ink itself is untouched underneath.
struct DiagramView: View {
    let diagram: RecognizedDiagram?
    let strokes: [InkStroke]
    let onShowInk: () -> Void
    var showControls = true

    private static let ink = Color(white: 0.13)
    private static let lineWidth: CGFloat = 2.5

    var body: some View {
        ZStack(alignment: .top) {
            Color.white
            if let diagram {
                Canvas { context, _ in draw(diagram, in: &context) }
            } else {
                ProgressView(L10n.Diagram.reading)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if showControls { statusBar.padding(.top, Theme.gutter) }
        }
        .environment(\.colorScheme, .light)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(summary)
        .accessibilityValue(diagram?.accessibilityDescription ?? "")
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            Label(summary, systemImage: "square.on.circle")
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
            Button(L10n.Diagram.backToInk, systemImage: "pencil.tip", action: onShowInk)
                .font(Theme.captionFont.weight(.semibold))
                .buttonStyle(.bordered)
                .tint(Theme.accent)
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
    }

    private var summary: String {
        guard let diagram else { return L10n.Diagram.reading }
        var parts = [
            L10n.Diagram.shapes(diagram.shapes.count),
            L10n.Diagram.connectors(diagram.connectors.count),
            L10n.Diagram.labels(diagram.labels.count)
        ]
        if !diagram.unrecognizedStrokeIDs.isEmpty {
            parts.append(L10n.Diagram.unrecognizedStrokes(diagram.unrecognizedStrokeIDs.count))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Drawing

    private func draw(_ diagram: RecognizedDiagram, in context: inout GraphicsContext) {
        let unrecognized = Set(diagram.unrecognizedStrokeIDs)
        for stroke in strokes where unrecognized.contains(stroke.id) {
            var path = Path()
            path.addLines(stroke.points.map(cgPoint))
            context.stroke(path, with: .color(.gray.opacity(0.35)), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        }
        for shape in diagram.shapes {
            let path = outline(shape)
            context.fill(path, with: .color(Theme.accent.opacity(0.06)))
            context.stroke(path, with: .color(Self.ink), lineWidth: Self.lineWidth)
        }
        for connector in diagram.connectors {
            drawConnector(connector, in: &context)
        }
        drawLabels(diagram, in: &context)
    }

    private func outline(_ shape: DiagramShape) -> Path {
        let rect = cgRect(shape.bounds)
        switch shape.kind {
        case .rectangle:
            return Path(roundedRect: rect, cornerRadius: min(12, min(rect.width, rect.height) * 0.18))
        case .ellipse:
            return Path(ellipseIn: rect)
        case .diamond:
            var path = Path()
            path.addLines([
                CGPoint(x: rect.midX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.midY),
                CGPoint(x: rect.midX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.midY)
            ])
            path.closeSubpath()
            return path
        }
    }

    private func drawConnector(_ connector: DiagramConnector, in context: inout GraphicsContext) {
        var points = connector.points.map(cgPoint)
        guard points.count >= 2 else { return }
        let headLength: CGFloat = 14
        // Stop the line at the base of each head so its butt never pokes
        // past the tip.
        if connector.arrowheadAtEnd { points[points.count - 1] = pulled(points[points.count - 1], toward: points[points.count - 2], by: headLength * 0.8) }
        if connector.arrowheadAtStart { points[0] = pulled(points[0], toward: points[1], by: headLength * 0.8) }
        var line = Path()
        line.addLines(points)
        context.stroke(line, with: .color(Self.ink), style: StrokeStyle(lineWidth: Self.lineWidth, lineCap: .round, lineJoin: .round))

        let original = connector.points.map(cgPoint)
        if connector.arrowheadAtEnd { context.fill(arrowhead(tip: original[original.count - 1], from: original[original.count - 2], length: headLength), with: .color(Self.ink)) }
        if connector.arrowheadAtStart { context.fill(arrowhead(tip: original[0], from: original[1], length: headLength), with: .color(Self.ink)) }
    }

    private func arrowhead(tip: CGPoint, from: CGPoint, length: CGFloat) -> Path {
        let angle = atan2(tip.y - from.y, tip.x - from.x)
        let spread = CGFloat.pi / 7
        var path = Path()
        path.move(to: tip)
        path.addLine(to: CGPoint(x: tip.x - length * cos(angle - spread), y: tip.y - length * sin(angle - spread)))
        path.addLine(to: CGPoint(x: tip.x - length * cos(angle + spread), y: tip.y - length * sin(angle + spread)))
        path.closeSubpath()
        return path
    }

    private func pulled(_ point: CGPoint, toward other: CGPoint, by distance: CGFloat) -> CGPoint {
        let dx = other.x - point.x, dy = other.y - point.y
        let length = max(hypot(dx, dy), 0.001)
        let step = min(distance, length / 2)
        return CGPoint(x: point.x + dx / length * step, y: point.y + dy / length * step)
    }

    /// Labels inside a shape are centered in it as lines in reading order;
    /// labels elsewhere sit where they were written.
    private func drawLabels(_ diagram: RecognizedDiagram, in context: inout GraphicsContext) {
        let byShape = Dictionary(grouping: diagram.labels.filter { $0.shapeID != nil }, by: { $0.shapeID! })
        for shape in diagram.shapes {
            guard let labels = byShape[shape.id]?.sorted(by: { $0.bounds.y < $1.bounds.y }) else { continue }
            let rect = cgRect(shape.bounds)
            let size = fontSize(for: labels, fitting: rect)
            let lineHeight = size * 1.3
            let top = rect.midY - lineHeight * CGFloat(labels.count) / 2 + lineHeight / 2
            for (index, label) in labels.enumerated() {
                let text = context.resolve(typeset(label.text, size: size))
                context.draw(text, at: CGPoint(x: rect.midX, y: top + lineHeight * CGFloat(index)), anchor: .center)
            }
        }
        for label in diagram.labels where label.shapeID == nil {
            let rect = cgRect(label.bounds)
            let text = context.resolve(typeset(label.text, size: fontSize(for: [label], fitting: nil)))
            context.draw(text, at: CGPoint(x: rect.midX, y: rect.midY), anchor: .center)
        }
    }

    /// Close to the handwriting's own height, shrunk so the widest line fits
    /// inside its shape.
    private func fontSize(for labels: [DiagramLabel], fitting rect: CGRect?) -> CGFloat {
        let written = labels.map { CGFloat($0.bounds.height) * 0.62 }.max() ?? 17
        var size = min(max(written, 14), 30)
        if let rect {
            let widest = labels.map { CGFloat($0.text.count) }.max() ?? 1
            // An average glyph is about 0.56 of the font size wide.
            size = min(size, (rect.width - 16) / max(widest * 0.56, 1), (rect.height - 8) / (CGFloat(labels.count) * 1.3))
        }
        return max(size, 11)
    }

    private func typeset(_ string: String, size: CGFloat) -> Text {
        Text(string).font(.system(size: size, weight: .medium, design: .rounded)).foregroundColor(Self.ink)
    }

    private func cgPoint(_ point: Point) -> CGPoint { CGPoint(x: point.x, y: point.y) }

    private func cgRect(_ rect: Rect) -> CGRect { CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height) }
}
