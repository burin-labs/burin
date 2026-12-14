import BurinCompanionKit
import PencilKit
import UIKit
import Vision

/// Turns PencilKit pages into a sketch `Submission`: a white-backed PNG per
/// page, a geometric summary of every stroke, and on-device handwriting
/// recognition. The IDE side decides what any of it means.
enum SketchRenderer {
    static func submission(pages: [PKDrawing], pageSize: CGSize, note: String?) async -> Submission {
        let rendered = await sketchPages(pages, pageSize: pageSize)
        return Submission(id: UUID().uuidString, note: note, attachments: [.sketch(Sketch(pages: rendered))])
    }

    /// Every page with ink: its render (over `background` when given, such
    /// as a screenshot being corrected), stroke geometry, and handwriting.
    static func sketchPages(_ pages: [PKDrawing], pageSize: CGSize, background: UIImage? = nil) async -> [SketchPage] {
        var rendered: [SketchPage] = []
        for (index, drawing) in pages.enumerated() where !drawing.strokes.isEmpty {
            let image = render(drawing, size: pageSize, background: background)
            let text = await recognizeText(in: image)
            rendered.append(SketchPage(
                index: index,
                width: pageSize.width,
                height: pageSize.height,
                png: image.pngData() ?? Data(),
                strokes: drawing.strokes.map(summary),
                recognizedText: text
            ))
        }
        return rendered
    }

    static func render(_ drawing: PKDrawing, size: CGSize, background: UIImage? = nil) -> UIImage {
        let bounds = CGRect(origin: .zero, size: size)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.5
        var ink = UIImage()
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            ink = drawing.image(from: bounds, scale: format.scale)
        }
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(bounds)
            background?.draw(in: bounds)
            ink.draw(in: bounds)
        }
    }

    /// The page's structure read from its ink and handwriting: the same
    /// typed diagram the clean view draws and the agent can be given.
    static func diagram(for drawing: PKDrawing, pageSize: CGSize) async -> RecognizedDiagram {
        let text = await recognizeText(in: render(drawing, size: pageSize))
        return InkRecognizer.recognize(strokes: inkStrokes(drawing), text: text)
    }

    static func inkStrokes(_ drawing: PKDrawing) -> [InkStroke] {
        drawing.strokes.map { stroke in
            let points = stroke.path.map { $0.location.applying(stroke.transform) }
            return InkStroke(id: strokeID(stroke, first: points.first ?? .zero), points: points.map { Point(x: $0.x, y: $0.y) })
        }
    }

    /// A stroke's identity is its creation time plus its first point, which a
    /// later edit to a different stroke never changes.
    private static func strokeID(_ stroke: PKStroke, first: CGPoint) -> String {
        String(format: "s%.3f-%.0f-%.0f", stroke.path.creationDate.timeIntervalSince1970, first.x, first.y)
    }

    static func summary(_ stroke: PKStroke) -> StrokeSummary {
        let path = stroke.path
        let points = path.map { $0.location.applying(stroke.transform) }
        let first = points.first ?? .zero
        let last = points.last ?? .zero
        let bounds = stroke.renderBounds
        let span = max(bounds.width, bounds.height, 1)
        let gap = hypot(last.x - first.x, last.y - first.y)
        return StrokeSummary(
            id: strokeID(stroke, first: first),
            bounds: Rect(x: round(bounds.minX), y: round(bounds.minY), width: round(bounds.width), height: round(bounds.height)),
            start: Point(x: round(first.x), y: round(first.y)),
            end: Point(x: round(last.x), y: round(last.y)),
            isClosed: points.count > 8 && gap < span * 0.2,
            pointCount: points.count,
            colorHex: hex(stroke.ink.color)
        )
    }

    static func recognizeText(in image: UIImage) async -> [TextRegion] {
        guard let cgImage = image.cgImage else { return [] }
        let size = image.size
        return await withCheckedContinuation { continuation in
            let request = VNRecognizeTextRequest { request, _ in
                let observations = (request.results as? [VNRecognizedTextObservation]) ?? []
                let regions = observations.compactMap { observation -> TextRegion? in
                    guard let candidate = observation.topCandidates(1).first else { return nil }
                    let box = observation.boundingBox
                    return TextRegion(
                        text: candidate.string,
                        bounds: Rect(
                            x: round(box.minX * size.width),
                            y: round((1 - box.maxY) * size.height),
                            width: round(box.width * size.width),
                            height: round(box.height * size.height)
                        ),
                        confidence: Double(candidate.confidence)
                    )
                }
                continuation.resume(returning: regions)
            }
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            let handler = VNImageRequestHandler(cgImage: cgImage)
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try handler.perform([request])
                } catch {
                    continuation.resume(returning: [])
                }
            }
        }
    }

    private static func hex(_ color: UIColor) -> String {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return String(format: "#%02X%02X%02X", Int(red * 255), Int(green * 255), Int(blue * 255))
    }
}
