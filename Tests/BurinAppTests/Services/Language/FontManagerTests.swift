@testable import BurinApp
import CoreText
import XCTest

@MainActor
final class FontManagerTests: XCTestCase {
    /// Checks the shipped files: the fonts by name may also be installed on this Mac.
    func testTheAppFindsTheFontsItShips() throws {
        let names = Set(FontManager.bundledFontURLs.flatMap { url in
            (CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor] ?? []).compactMap {
                CTFontDescriptorCopyAttribute($0, kCTFontNameAttribute) as? String
            }
        })
        XCTAssertTrue(names.isSuperset(of: [FontManager.nerdFontName, FontManager.nerdFontBoldName]), "\(names)")
        XCTAssertTrue(names.contains { $0.hasPrefix(FontManager.manropeFontName) }, "\(names)")
    }
}
