import Foundation

/// SVG export for canvas documents.
public enum CanvasSVGExporter {

    /// Export a canvas document to SVG XML string.
    public static func export(_ document: CanvasDocumentData) -> String {
        let elements = document.visibleElements
        guard !elements.isEmpty else {
            return svgWrap(width: 100, height: 100, content: "")
        }

        // Compute bounds
        var minX: Double = .infinity, minY: Double = .infinity
        var maxX: Double = -.infinity, maxY: Double = -.infinity
        for el in elements {
            let f = el.frame
            minX = min(minX, f.minX)
            minY = min(minY, f.minY)
            maxX = max(maxX, f.maxX)
            maxY = max(maxY, f.maxY)
        }
        let padding: Double = 20
        let width = maxX - minX + padding * 2
        let height = maxY - minY + padding * 2
        let offsetX = -minX + padding
        let offsetY = -minY + padding

        var content = ""
        // Arrow marker definition
        content += """
          <defs>
            <marker id="arrowhead" markerWidth="10" markerHeight="7" \
        refX="10" refY="3.5" orient="auto">
              <polygon points="0 0, 10 3.5, 0 7" fill="currentColor"/>
            </marker>
          </defs>\n
        """

        for el in elements {
            content += renderElement(el, offsetX: offsetX, offsetY: offsetY)
        }

        return svgWrap(width: width, height: height, content: content)
    }

    private static func svgWrap(width: Double, height: Double, content: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <svg xmlns="http://www.w3.org/2000/svg" \
        width="\(Int(width))" height="\(Int(height))" \
        viewBox="0 0 \(Int(width)) \(Int(height))">
        \(content)</svg>
        """
    }

    private static func renderElement(
        _ el: CanvasElement,
        offsetX: Double,
        offsetY: Double
    ) -> String {
        let color = mapColor(el.strokeColor.value)
        let sw = el.strokeWidth.value

        switch el.elementKind {
        case .shape:
            return renderShape(el, offsetX: offsetX, offsetY: offsetY, color: color, sw: sw)
        case .arrow:
            return renderArrow(el, offsetX: offsetX, offsetY: offsetY, color: color, sw: sw)
        case .text:
            let tx = el.x.value + offsetX
            let ty = el.y.value + offsetY + 16
            return "  <text x=\"\(Int(tx))\" y=\"\(Int(ty))\" " +
                "font-family=\"sans-serif\" font-size=\"14\" " +
                "fill=\"\(color)\">\(escapeXml(el.label.value))</text>\n"
        case .stickyNote:
            return renderStickyNote(el, offsetX: offsetX, offsetY: offsetY)
        case .none:
            return ""
        }
    }

    private static func renderShape(
        _ el: CanvasElement,
        offsetX: Double,
        offsetY: Double,
        color: String,
        sw: Double
    ) -> String {
        let x = el.x.value + offsetX
        let y = el.y.value + offsetY
        let w = el.width.value
        let h = el.height.value
        let label = el.label.value

        var svg = ""
        switch el.shape {
        case .circle:
            let r = w / 2
            svg += "  <circle cx=\"\(Int(x + r))\" cy=\"\(Int(y + r))\" r=\"\(Int(r))\" " +
                "fill=\"none\" stroke=\"\(color)\" stroke-width=\"\(sw)\"/>\n"
        case .ellipse:
            svg += "  <ellipse cx=\"\(Int(x + w / 2))\" cy=\"\(Int(y + h / 2))\" " +
                "rx=\"\(Int(w / 2))\" ry=\"\(Int(h / 2))\" " +
                "fill=\"none\" stroke=\"\(color)\" stroke-width=\"\(sw)\"/>\n"
        case .triangle:
            let pts = "\(Int(x + w / 2)),\(Int(y)) " +
                "\(Int(x + w)),\(Int(y + h)) " +
                "\(Int(x)),\(Int(y + h))"
            svg += "  <polygon points=\"\(pts)\" " +
                "fill=\"none\" stroke=\"\(color)\" stroke-width=\"\(sw)\"/>\n"
        case .diamond:
            let pts = "\(Int(x + w / 2)),\(Int(y)) " +
                "\(Int(x + w)),\(Int(y + h / 2)) " +
                "\(Int(x + w / 2)),\(Int(y + h)) " +
                "\(Int(x)),\(Int(y + h / 2))"
            svg += "  <polygon points=\"\(pts)\" " +
                "fill=\"none\" stroke=\"\(color)\" stroke-width=\"\(sw)\"/>\n"
        default:
            svg += "  <rect x=\"\(Int(x))\" y=\"\(Int(y))\" " +
                "width=\"\(Int(w))\" height=\"\(Int(h))\" " +
                "fill=\"none\" stroke=\"\(color)\" stroke-width=\"\(sw)\"/>\n"
        }

        if !label.isEmpty {
            svg += "  <text x=\"\(Int(x + w / 2))\" y=\"\(Int(y + h / 2 + 5))\" " +
                "text-anchor=\"middle\" font-family=\"sans-serif\" font-size=\"14\" " +
                "fill=\"\(color)\">\(escapeXml(label))</text>\n"
        }

        return svg
    }

    private static func renderArrow(
        _ el: CanvasElement,
        offsetX: Double,
        offsetY: Double,
        color: String,
        sw: Double
    ) -> String {
        let x1 = el.x.value + offsetX
        let y1 = el.y.value + offsetY
        let x2 = el.width.value + offsetX
        let y2 = el.height.value + offsetY
        return "  <line x1=\"\(Int(x1))\" y1=\"\(Int(y1))\" " +
            "x2=\"\(Int(x2))\" y2=\"\(Int(y2))\" " +
            "stroke=\"\(color)\" stroke-width=\"\(sw)\" " +
            "marker-end=\"url(#arrowhead)\"/>\n"
    }

    private static func renderStickyNote(
        _ el: CanvasElement,
        offsetX: Double,
        offsetY: Double
    ) -> String {
        let x = el.x.value + offsetX
        let y = el.y.value + offsetY
        let w = el.width.value
        let h = el.height.value
        var svg = "  <rect x=\"\(Int(x))\" y=\"\(Int(y))\" " +
            "width=\"\(Int(w))\" height=\"\(Int(h))\" " +
            "fill=\"#FFF9C4\" stroke=\"#F9A825\" stroke-width=\"1\" rx=\"4\"/>\n"
        if !el.label.value.isEmpty {
            svg += "  <text x=\"\(Int(x + 8))\" y=\"\(Int(y + 20))\" " +
                "font-family=\"sans-serif\" font-size=\"12\" " +
                "fill=\"#333\">\(escapeXml(el.label.value))</text>\n"
        }
        return svg
    }

    private static func mapColor(_ color: String) -> String {
        switch color {
        case "black": return "#333333"
        case "red": return "#E53935"
        case "blue": return "#1E88E5"
        case "green": return "#43A047"
        case "orange": return "#FB8C00"
        case "purple": return "#8E24AA"
        case "teal": return "#00897B"
        default: return "#333333"
        }
    }

    private static func escapeXml(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
