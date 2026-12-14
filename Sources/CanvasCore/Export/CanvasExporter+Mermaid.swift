import Foundation

/// Mermaid diagram export for canvas documents.
public enum CanvasMermaidExporter {

    /// Export a canvas document to Mermaid flowchart syntax.
    public static func export(_ document: CanvasDocumentData) -> String {
        let elements = document.visibleElements
        guard !elements.isEmpty else { return "flowchart TD\n" }

        var lines: [String] = ["flowchart TD"]
        var nodeIds: [String: String] = [:]
        var nodeCounter = 0

        // First pass: create node IDs for shapes
        for el in elements where el.elementKind == .shape || el.elementKind == .stickyNote {
            let nodeId = "N\(nodeCounter)"
            nodeCounter += 1
            nodeIds[el.id.stringKey] = nodeId
            let label = el.label.value.isEmpty ? el.shape?.rawValue ?? "node" : el.label.value
            let safeLabel = label.replacingOccurrences(of: "\"", with: "'")
            lines.append("    \(nodeId)\(shapeWrap(el.shape, label: safeLabel))")
        }

        // Second pass: create edges from arrows
        for el in elements where el.elementKind == .arrow {
            let sourceKey = el.arrowSourceId.value
            let targetKey = el.arrowTargetId.value
            guard !sourceKey.isEmpty && !targetKey.isEmpty,
                  let sourceNode = nodeIds[sourceKey],
                  let targetNode = nodeIds[targetKey] else { continue }

            let labels = el.arrowLabels.value
            let edgeLabel = labels.first(where: { $0.position == .middle })?.text
                ?? labels.first?.text

            if let label = edgeLabel, !label.isEmpty {
                let safe = label.replacingOccurrences(of: "\"", with: "'")
                lines.append("    \(sourceNode) -->|\"\(safe)\"| \(targetNode)")
            } else {
                lines.append("    \(sourceNode) --> \(targetNode)")
            }
        }

        // Text elements as comments
        for el in elements where el.elementKind == .text && !el.label.value.isEmpty {
            lines.append("    %% \(el.label.value)")
        }

        return lines.joined(separator: "\n") + "\n"
    }

    /// Map shape kind to Mermaid node syntax.
    private static func shapeWrap(_ shape: ShapeKind?, label: String) -> String {
        switch shape {
        case .rectangle, .square:
            return "[\"\(label)\"]"
        case .circle:
            return "((\"\(label)\"))"
        case .diamond:
            return "{\"\(label)\"}"
        case .cylinder:
            return "[(\"\(label)\")]"
        case .triangle:
            return ">\"\(label)\"]"
        case .stickyNote, .ellipse:
            return "(\"\(label)\")"
        case .none:
            return "[\"\(label)\"]"
        }
    }
}
