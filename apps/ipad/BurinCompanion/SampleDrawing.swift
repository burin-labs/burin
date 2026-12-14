#if DEBUG
import CoreText
import PencilKit
import UIKit

/// A hand-drawn-looking architecture sketch for checking the diagram view
/// where a Pencil cannot reach, such as the simulator: wobbly boxes, an
/// ellipse, a diamond, arrows drawn as shaft plus head or in one stroke,
/// and labels written as glyph outlines Vision can read.
enum SampleDrawing {
    static func make() -> PKDrawing {
        var sketch = Sketcher()
        sketch.box(x: 90, y: 150, width: 230, height: 120)
        sketch.write("IDE", centeredAt: CGPoint(x: 205, y: 210))
        sketch.box(x: 470, y: 140, width: 250, height: 130, overshoot: 18)
        sketch.write("Harn VM", centeredAt: CGPoint(x: 595, y: 205))
        sketch.ellipse(center: CGPoint(x: 300, y: 520), rx: 140, ry: 70)
        sketch.write("Tools", centeredAt: CGPoint(x: 300, y: 520))
        sketch.diamond(center: CGPoint(x: 640, y: 540), halfWidth: 120, halfHeight: 85)
        sketch.write("Approve?", centeredAt: CGPoint(x: 640, y: 540))
        // Shaft stopping short of the box, then a separate V.
        sketch.line([CGPoint(x: 330, y: 205), CGPoint(x: 455, y: 212)])
        sketch.line([CGPoint(x: 436, y: 196), CGPoint(x: 457, y: 212), CGPoint(x: 436, y: 228)])
        sketch.write("calls", centeredAt: CGPoint(x: 395, y: 170), size: 24)
        // One stroke: shaft, barb, back to the tip, other barb.
        let tip = CGPoint(x: 360, y: 448)
        sketch.line([CGPoint(x: 540, y: 285), tip, CGPoint(x: 382, y: 446), tip, CGPoint(x: 370, y: 428)])
        sketch.line([CGPoint(x: 445, y: 525), CGPoint(x: 512, y: 532)])
        sketch.line([CGPoint(x: 496, y: 518), CGPoint(x: 516, y: 532), CGPoint(x: 494, y: 546)])
        // A doodle the recognizer should leave alone.
        sketch.line((0...60).map { step in
            let t = Double(step) / 60 * 3 * .pi
            return CGPoint(x: 70 + 14 * t - 30 * sin(t), y: 380 + 40 * cos(t) + 6 * t)
        })
        // Drawn on an 800-point page; scaled to fit the canvas beside both panes.
        return PKDrawing(strokes: sketch.strokes).transformed(using: CGAffineTransform(scaleX: 0.8, y: 0.8))
    }

    private struct Sketcher {
        var strokes: [PKStroke] = []
        private var seed: UInt64 = 0x2545_F491_4F6C_DD1D

        mutating func box(x: Double, y: Double, width: Double, height: Double, overshoot: Double = 8) {
            let r = 9.0
            line([
                CGPoint(x: x + width / 2, y: y), CGPoint(x: x + width - r, y: y + 1), CGPoint(x: x + width, y: y + r),
                CGPoint(x: x + width + 2, y: y + height - r), CGPoint(x: x + width - r, y: y + height),
                CGPoint(x: x + r, y: y + height - 2), CGPoint(x: x, y: y + height - r), CGPoint(x: x - 1, y: y + r),
                CGPoint(x: x + r, y: y), CGPoint(x: x + width / 2 + overshoot, y: y + 3)
            ])
        }

        mutating func ellipse(center: CGPoint, rx: Double, ry: Double) {
            strokes.append(stroke((0...80).map { step in
                let angle = Double(step) / 80 * 2 * .pi * 1.05 - 2.2
                return CGPoint(x: center.x + rx * cos(angle) + wobble(2.5), y: center.y + ry * sin(angle) + wobble(2.5))
            }))
        }

        mutating func diamond(center: CGPoint, halfWidth: Double, halfHeight: Double) {
            line([
                CGPoint(x: center.x, y: center.y - halfHeight), CGPoint(x: center.x + halfWidth, y: center.y),
                CGPoint(x: center.x, y: center.y + halfHeight), CGPoint(x: center.x - halfWidth, y: center.y),
                CGPoint(x: center.x + 6, y: center.y - halfHeight + 4)
            ])
        }

        mutating func line(_ corners: [CGPoint]) {
            var points: [CGPoint] = []
            for (a, b) in zip(corners, corners.dropFirst()) {
                let steps = max(1, Int(hypot(b.x - a.x, b.y - a.y) / 5))
                for step in 0..<steps {
                    let t = Double(step) / Double(steps)
                    points.append(CGPoint(x: a.x + (b.x - a.x) * t + wobble(1.8), y: a.y + (b.y - a.y) * t + wobble(1.8)))
                }
            }
            points.append(corners[corners.count - 1])
            strokes.append(stroke(points))
        }

        /// Each glyph contour becomes one stroke, like a letter drawn in parts.
        mutating func write(_ text: String, centeredAt center: CGPoint, size: CGFloat = 30) {
            let font = CTFontCreateWithName("Noteworthy-Bold" as CFString, size, nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
            let width = CTLineGetTypographicBounds(line, nil, nil, nil)
            let origin = CGPoint(x: center.x - width / 2, y: center.y + size * 0.35)
            for run in (CTLineGetGlyphRuns(line) as? [CTRun]) ?? [] {
                let count = CTRunGetGlyphCount(run)
                var glyphs = [CGGlyph](repeating: 0, count: count)
                var positions = [CGPoint](repeating: .zero, count: count)
                CTRunGetGlyphs(run, CFRange(), &glyphs)
                CTRunGetPositions(run, CFRange(), &positions)
                for (glyph, position) in zip(glyphs, positions) {
                    guard let path = CTFontCreatePathForGlyph(font, glyph, nil) else { continue }
                    // Glyph space is y-up; the page is y-down.
                    let place = CGAffineTransform(translationX: origin.x + position.x, y: origin.y).scaledBy(x: 1, y: -1)
                    for contour in contours(path) where contour.count > 1 {
                        strokes.append(stroke(contour.map { $0.applying(place) }, width: 2.5))
                    }
                }
            }
        }

        private func contours(_ path: CGPath) -> [[CGPoint]] {
            var contours: [[CGPoint]] = []
            var current: [CGPoint] = []
            path.applyWithBlock { element in
                let e = element.pointee
                let last = current.last ?? .zero
                switch e.type {
                case .moveToPoint:
                    if !current.isEmpty { contours.append(current) }
                    current = [e.points[0]]
                case .addLineToPoint:
                    current.append(e.points[0])
                case .addQuadCurveToPoint:
                    for step in 1...6 {
                        let t = Double(step) / 6, u = 1 - t
                        current.append(CGPoint(
                            x: u * u * last.x + 2 * u * t * e.points[0].x + t * t * e.points[1].x,
                            y: u * u * last.y + 2 * u * t * e.points[0].y + t * t * e.points[1].y
                        ))
                    }
                case .addCurveToPoint:
                    for step in 1...8 {
                        let t = Double(step) / 8, u = 1 - t
                        let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
                        current.append(CGPoint(
                            x: a * last.x + b * e.points[0].x + c * e.points[1].x + d * e.points[2].x,
                            y: a * last.y + b * e.points[0].y + c * e.points[1].y + d * e.points[2].y
                        ))
                    }
                case .closeSubpath:
                    if let first = current.first { current.append(first) }
                @unknown default:
                    break
                }
            }
            if !current.isEmpty { contours.append(current) }
            return contours
        }

        private mutating func stroke(_ points: [CGPoint], width: CGFloat = 4) -> PKStroke {
            let controlPoints = points.enumerated().map { index, point in
                PKStrokePoint(location: point, timeOffset: Double(index) * 0.008, size: CGSize(width: width, height: width), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
            }
            // Distinct creation times keep stroke identities distinct.
            let created = Date(timeIntervalSince1970: 1_790_000_000 + Double(strokes.count))
            return PKStroke(ink: PKInk(.pen, color: .black), path: PKStrokePath(controlPoints: controlPoints, creationDate: created))
        }

        private mutating func wobble(_ amplitude: Double) -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return (Double(seed >> 11) / Double(1 << 53) * 2 - 1) * amplitude
        }
    }
}
#endif
