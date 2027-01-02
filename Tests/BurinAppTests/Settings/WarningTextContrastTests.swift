import AppKit
import BurinCore
import XCTest
@testable import BurinApp

/// The model cards print what a model still needs in the warning colour.
final class WarningTextContrastTests: XCTestCase {
    func testWarningAndMutedTextAreReadableOnCards() {
        for pack in BurinThemePack.allCases {
            for scheme in BurinResolvedColorScheme.allCases {
                let roles = pack.colors(for: scheme).roles
                let card = roles.surfaceMuted.nsColor
                for (name, text) in [("warning", roles.warning.nsColor), ("muted", roles.muted.nsColor)] {
                    let ratio = contrast(text, card)
                    XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(name) in \(pack.rawValue)/\(scheme.rawValue)")
                }
            }
        }
    }

    /// WCAG contrast ratio of two solid colours.
    private func contrast(_ first: NSColor, _ second: NSColor) -> Double {
        func luminance(_ color: NSColor) -> Double {
            let rgb = color.usingColorSpace(.sRGB)!
            XCTAssertEqual(rgb.alphaComponent, 1)
            return zip([rgb.redComponent, rgb.greenComponent, rgb.blueComponent], [0.2126, 0.7152, 0.0722])
                .reduce(0) { total, part in
                    let value = Double(part.0)
                    return total + part.1 * (value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4))
                }
        }
        let pair = [luminance(first), luminance(second)].sorted()
        return (pair[1] + 0.05) / (pair[0] + 0.05)
    }
}
