import XCTest
@testable import BurinCore

final class PragmaExtractorTests: XCTestCase {
    func testPythonLanguageNameUsesHashPragmas() {
        let match = PragmaExtractor.extract(from: "# TODO: handle retries", language: "python")

        XCTAssertEqual(match?.kind, .todo)
        XCTAssertEqual(match?.name, "handle retries")
    }

    func testShellLanguageUsesHashPragmas() {
        let match = PragmaExtractor.extract(from: "# MARK: - setup", language: "sh")

        XCTAssertEqual(match?.kind, .mark)
        XCTAssertEqual(match?.name, "setup")
        XCTAssertEqual(match?.hasSeparator, true)
    }
}
