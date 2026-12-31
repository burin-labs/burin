import AppKit
import XCTest
@testable import BurinApp

/// The minimap paints each character in the color the editor's highlighter
/// gives it, so a keyword cell must read as the keyword hue, not as plain text.
@MainActor
final class MinimapRenderingTests: XCTestCase {
    func testKeywordCellUsesTheKeywordColor() throws {
        let colors = ThemeColors.builtIn(pack: .cornflowerGarden, scheme: .dark)
        let highlighter = MultiLanguageHighlighter()
        let view = makeView(highlighter: highlighter)
        view.show(source("func f() {}\n"), themeColors: colors)

        let rep = NSBitmapImageRep(cgImage: try renderedImage(in: view))
        let scale = CGFloat(rep.pixelsWide) / view.bounds.width
        // Center of the first cell: x starts at 2, cells are 4 wide, 6 tall.
        let pixel = try XCTUnwrap(rep.colorAt(x: Int(3 * scale), y: Int(2 * scale))?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(pixel.alphaComponent, 0, "the keyword cell was not drawn")

        let keyword = try XCTUnwrap(highlighter.colorForTokenType(.keyword, colors: colors).usingColorSpace(.sRGB))
        let plain = try XCTUnwrap(highlighter.colorForTokenType(.text, colors: colors).usingColorSpace(.sRGB))
        XCTAssertLessThan(distance(pixel, keyword), distance(pixel, plain))
    }

    /// Scrolling re-sends the same text; an edit sent while a render is running
    /// must still win.
    func testScrollingKeepsThePictureAndTheLastEditWins() throws {
        let colors = ThemeColors.builtIn(pack: .cornflowerGarden, scheme: .dark)
        let view = makeView(highlighter: MultiLanguageHighlighter())
        view.show(source("a\n"), themeColors: colors)
        let first = try renderedImage(in: view)

        view.show(source("a\n"), themeColors: colors)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(view.textImage === first)

        view.show(source("a b\n"), themeColors: colors)
        view.show(source("a b c\n"), themeColors: colors)
        let deadline = Date().addingTimeInterval(5)
        // The third cell pair is drawn only for the newest text.
        while alpha(of: view.textImage, x: 2 + 4 * 4 + 1, in: view) == 0, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertGreaterThan(alpha(of: view.textImage, x: 2 + 4 * 4 + 1, in: view), 0)
    }

    private func makeView(highlighter: MultiLanguageHighlighter) -> MinimapNSView {
        let view = MinimapNSView(highlighter: highlighter)
        view.frame = NSRect(x: 0, y: 0, width: 80, height: 40)
        return view
    }

    private func source(_ content: String) -> MinimapNSView.Source {
        MinimapNSView.Source(
            content: content, language: "swift", scaledLineHeight: 8, scaledCharWidth: 4, viewportHeight: 40
        )
    }

    private func renderedImage(in view: MinimapNSView) throws -> CGImage {
        let deadline = Date().addingTimeInterval(5)
        while view.textImage == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return try XCTUnwrap(view.textImage)
    }

    private func alpha(of image: CGImage?, x: CGFloat, in view: NSView) -> CGFloat {
        guard let image else { return 0 }
        let rep = NSBitmapImageRep(cgImage: image)
        let scale = CGFloat(rep.pixelsWide) / view.bounds.width
        return rep.colorAt(x: Int(x * scale), y: Int(2 * scale))?.alphaComponent ?? 0
    }

    private func distance(_ lhs: NSColor, _ rhs: NSColor) -> CGFloat {
        abs(lhs.redComponent - rhs.redComponent)
            + abs(lhs.greenComponent - rhs.greenComponent)
            + abs(lhs.blueComponent - rhs.blueComponent)
    }
}
