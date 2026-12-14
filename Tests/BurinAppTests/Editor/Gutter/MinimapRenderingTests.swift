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
        let view = MinimapNSView(highlighter: highlighter)
        view.content = "func f() {}\n"
        view.language = "swift"
        view.themeColors = colors
        view.scaledLineHeight = 8
        view.scaledCharWidth = 4
        view.viewportHeight = 40
        view.frame = NSRect(x: 0, y: 0, width: 80, height: 40)

        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / view.bounds.width
        // Center of the first cell: x starts at 2, cells are 4 wide, 6 tall.
        let pixel = try XCTUnwrap(rep.colorAt(x: Int(3 * scale), y: Int(2 * scale))?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(pixel.alphaComponent, 0, "the keyword cell was not drawn")

        let keyword = try XCTUnwrap(highlighter.colorForTokenType(.keyword, colors: colors).usingColorSpace(.sRGB))
        let plain = try XCTUnwrap(highlighter.colorForTokenType(.text, colors: colors).usingColorSpace(.sRGB))
        XCTAssertLessThan(distance(pixel, keyword), distance(pixel, plain))
    }

    private func distance(_ lhs: NSColor, _ rhs: NSColor) -> CGFloat {
        abs(lhs.redComponent - rhs.redComponent)
            + abs(lhs.greenComponent - rhs.greenComponent)
            + abs(lhs.blueComponent - rhs.blueComponent)
    }
}
