import XCTest
@testable import BurinCore

final class GlobMatcherTests: XCTestCase {
    func testSingleStarDoesNotCrossSlash() {
        let matcher = GlobMatcher(pattern: "src/*.swift")
        XCTAssertTrue(matcher.matches("src/foo.swift"))
        XCTAssertFalse(matcher.matches("src/nested/foo.swift"))
    }

    func testDoubleStarCrossesSlash() {
        let matcher = GlobMatcher(pattern: "src/**/*.swift")
        XCTAssertTrue(matcher.matches("src/nested/foo.swift"))
        XCTAssertTrue(matcher.matches("src/a/b/foo.swift"))
        XCTAssertFalse(matcher.matches("src/foo.swift"))
        XCTAssertFalse(matcher.matches("other/foo.swift"))
    }

    func testQuestionMarkIsOneCharacter() {
        let matcher = GlobMatcher(pattern: "fo?.swift")
        XCTAssertTrue(matcher.matches("foo.swift"))
        XCTAssertFalse(matcher.matches("fo.swift"))
        XCTAssertFalse(matcher.matches("fooo.swift"))
    }

    func testStandardizedPathFallback() {
        let matcher = GlobMatcher(pattern: "foo.swift")
        XCTAssertTrue(matcher.matches("./foo.swift"))
        XCTAssertTrue(matcher.matches("foo.swift"))
    }

    func testBasenameOptionMatchesExtensionOnNestedPath() {
        let without = GlobMatcher(pattern: "*.tex")
        let withBase = GlobMatcher(pattern: "*.tex", options: .matchBasename)
        XCTAssertFalse(without.matches("/docs/paper.tex"))
        XCTAssertTrue(withBase.matches("/docs/paper.tex"))
        XCTAssertTrue(withBase.matches("paper.tex"))
        XCTAssertFalse(withBase.matches("/docs/paper.md"))
    }

    func testLoneStarIsOneSegmentNotMatchAll() {
        let matcher = GlobMatcher(pattern: "*")
        XCTAssertTrue(matcher.matches("foo"))
        XCTAssertFalse(matcher.matches("foo/bar"))
    }
}
