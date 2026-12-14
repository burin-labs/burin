import XCTest
@testable import BurinCore

final class CoreToolExecutorSearchTests: XCTestCase {

    func testRegexMetacharNoMatchesSuggestsEscapedLiteralRetry() {
        let message = CoreToolExecutor.noMatchesMessage(pattern: "DiskManager()")

        XCTAssertTrue(message.contains("No matches found"))
        XCTAssertTrue(message.contains("regular expressions"))
        XCTAssertTrue(message.contains(#"DiskManager\(\)"#))
        XCTAssertTrue(message.contains("simpler identifier"))
    }

    func testRegexParseFailureSuggestsEscapedLiteralRetry() {
        let message = CoreToolExecutor.searchFailureMessage(
            backendMessage: "regex parse error: unclosed group",
            pattern: "DiskManager("
        )

        XCTAssertTrue(message.contains("Search failed"))
        XCTAssertTrue(message.contains("regular expressions"))
        XCTAssertTrue(message.contains(#"DiskManager\("#))
    }

    func testPlainIdentifierNoMatchesDoesNotAddRegexHint() {
        let message = CoreToolExecutor.noMatchesMessage(pattern: "DiskManager")

        XCTAssertEqual(message, "No matches found for 'DiskManager'")
    }
}
