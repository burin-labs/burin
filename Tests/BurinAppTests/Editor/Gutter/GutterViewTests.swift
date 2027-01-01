import XCTest
@testable import BurinApp

/// Width transitions through the actual gutter view.
@MainActor
final class GutterViewTests: XCTestCase {
    func testGutterWidthExpandsWithBlame() {
        let gutter = makeGutterView()
        gutter.updateBlame([BlameLine(lineNumber: 1, commitHash: "abc", author: "author", date: Date(), summary: "init")], show: true)
        XCTAssertGreaterThan(gutter.gutterWidth, gutter.baseGutterWidth)
    }

    func testGutterWidthReturnsToBaseWithoutBlame() {
        let gutter = makeGutterView()
        gutter.updateBlame([BlameLine(lineNumber: 1, commitHash: "abc", author: "author", date: Date(), summary: "init")], show: true)
        gutter.updateBlame([], show: false)
        XCTAssertEqual(gutter.gutterWidth, gutter.baseGutterWidth)
    }

    func testBlameStaysInItsColumnInEveryLanguage() throws {
        let month = 30.0 * 86_400
        for language in ["de", "en", "es", "fr", "it", "ja", "ko", "pt-BR", "ru", "zh-Hans"] {
            let locale = Locale(identifier: language)
            let labels = [10 * 60, 59 * 60, 23 * 3_600, 8 * 86_400, 10.5 * month, 11.5 * month].map {
                Date(timeIntervalSinceNow: -$0).timeAgo(locale: locale)
            }
            for label in labels + ["a label that is far too long for the column"] {
                let gutter = makeGutterView()
                gutter.updateBlame(
                    [BlameLine(lineNumber: 1, commitHash: "abc", author: "Wwwwwwwwwwwwww", date: Date(), summary: "")],
                    show: true
                )
                gutter.blameAges = (.now, ["abc": label])
                let ink = try inkedColumns(of: gutter)
                XCTAssertGreaterThan(try XCTUnwrap(ink.max()), Int(gutter.baseGutterWidth) + 80, label)
                XCTAssertLessThanOrEqual(try XCTUnwrap(ink.max()), Int(gutter.gutterWidth) - 6, "\(language): \(label)")
            }
        }
    }

    /// The points from the left where the blame text of line 1 leaves a mark.
    private func inkedColumns(of gutter: GutterView) throws -> [Int] {
        let width = Int(gutter.gutterWidth) + 200
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 20, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        gutter.drawBlameAnnotation(lineNumber: 1, at: 0, lineHeight: 20)
        NSGraphicsContext.current?.flushGraphics()
        return (0..<width).filter { x in
            (0..<20).contains { (bitmap.colorAt(x: x, y: $0)?.alphaComponent ?? 0) > 0.05 }
        }
    }

    private func makeGutterView() -> GutterView {
        let textView = NSTextView()
        let scrollView = NSScrollView()
        return GutterView(textView: textView, scrollView: scrollView)
    }
}
