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

    private func makeGutterView() -> GutterView {
        let textView = NSTextView()
        let scrollView = NSScrollView()
        return GutterView(textView: textView, scrollView: scrollView)
    }
}
