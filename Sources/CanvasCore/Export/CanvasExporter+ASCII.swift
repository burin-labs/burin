import Foundation

/// ASCII art export for canvas documents using box-drawing characters.
public enum CanvasASCIIExporter {

    /// Export a canvas document to ASCII art.
    public static func export(_ document: CanvasDocumentData, scale: Double = 0.1) -> String {
        let elements = document.visibleElements
        guard !elements.isEmpty else { return "(empty canvas)" }

        var minX: Double = .infinity, minY: Double = .infinity
        var maxX: Double = -.infinity, maxY: Double = -.infinity
        for el in elements {
            let f = el.frame
            minX = min(minX, f.minX)
            minY = min(minY, f.minY)
            maxX = max(maxX, f.maxX)
            maxY = max(maxY, f.maxY)
        }

        let cols = min(Int((maxX - minX) * scale) + 4, 120)
        let rows = min(Int((maxY - minY) * scale) + 4, 80)
        var ctx = GridContext(rows: rows, cols: cols)

        for el in elements {
            let cx = Int((el.x.value - minX) * scale) + 1
            let cy = Int((el.y.value - minY) * scale) + 1
            let cw = max(Int(el.width.value * scale), 3)
            let ch = max(Int(el.height.value * scale), 1)

            switch el.elementKind {
            case .shape, .stickyNote:
                ctx.drawBox(x: cx, y: cy, w: cw, h: ch, label: el.label.value)
            case .arrow:
                let ex = Int((el.width.value - minX) * scale) + 1
                let ey = Int((el.height.value - minY) * scale) + 1
                ctx.drawArrow(x1: cx, y1: cy, x2: ex, y2: ey)
            case .text:
                ctx.drawText(x: cx, y: cy, text: el.label.value)
            case .none:
                break
            }
        }

        return ctx.grid.map { String($0) }.joined(separator: "\n")
    }
}

// MARK: - Grid context

private struct GridContext {
    var grid: [[Character]]
    let rows: Int
    let cols: Int

    init(rows: Int, cols: Int) {
        self.rows = rows
        self.cols = cols
        self.grid = Array(repeating: Array(repeating: Character(" "), count: cols), count: rows)
    }

    mutating func set(x: Int, y: Int, char: Character) {
        guard y >= 0 && y < rows && x >= 0 && x < cols else { return }
        grid[y][x] = char
    }

    mutating func drawText(x: Int, y: Int, text: String) {
        for (i, ch) in text.enumerated() {
            set(x: x + i, y: y, char: ch)
        }
    }

    mutating func drawBox(x: Int, y: Int, w: Int, h: Int, label: String) {
        set(x: x, y: y, char: "+")
        for dx in 1..<(w - 1) { set(x: x + dx, y: y, char: "-") }
        set(x: x + w - 1, y: y, char: "+")

        for dy in 1..<h {
            set(x: x, y: y + dy, char: "|")
            set(x: x + w - 1, y: y + dy, char: "|")
        }

        if h > 1 {
            set(x: x, y: y + h, char: "+")
            for dx in 1..<(w - 1) { set(x: x + dx, y: y + h, char: "-") }
            set(x: x + w - 1, y: y + h, char: "+")
        }

        if !label.isEmpty {
            let labelY = y + max(h / 2, 1)
            let truncated = String(label.prefix(max(w - 2, 0)))
            let labelX = x + 1 + max((w - 2 - truncated.count) / 2, 0)
            drawText(x: labelX, y: labelY, text: truncated)
        }
    }

    mutating func drawArrow(x1: Int, y1: Int, x2: Int, y2: Int) {
        if abs(y2 - y1) < 2 {
            let (startX, endX) = (min(x1, x2), max(x1, x2))
            for dx in startX...endX { set(x: dx, y: y1, char: "-") }
            set(x: endX, y: y1, char: ">")
        } else if abs(x2 - x1) < 2 {
            let (startY, endY) = (min(y1, y2), max(y1, y2))
            for dy in startY...endY { set(x: x1, y: dy, char: "|") }
            set(x: x1, y: endY, char: "v")
        } else {
            for dx in stride(from: x1, through: x2, by: x2 > x1 ? 1 : -1) {
                set(x: dx, y: y1, char: "-")
            }
            for dy in stride(from: y1, through: y2, by: y2 > y1 ? 1 : -1) {
                set(x: x2, y: dy, char: "|")
            }
            set(x: x2, y: y2, char: y2 > y1 ? "v" : "^")
        }
    }
}
