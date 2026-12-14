import XCTest
import LanguageServerProtocol
@testable import LSPClient

final class LSPWorkProgressTests: XCTestCase {
    func testOneFinishedTaskCannotHideAnotherActiveTask() {
        var progress = LSPWorkProgress()
        progress.record(token: .string("workspace"), completed: false)
        progress.record(token: .integer(42), completed: false)
        progress.record(token: .integer(42), completed: true)
        XCTAssertFalse(progress.satisfies(forCompletion: true, after: 0))
        XCTAssertTrue(progress.active.contains(.string("workspace")))
        progress.record(token: .string("workspace"), completed: true)
        XCTAssertTrue(progress.satisfies(forCompletion: true, after: 0))
    }

    func testUnmatchedAndDuplicateEndsCannotInventCompletion() {
        var progress = LSPWorkProgress()
        progress.record(token: .string("unknown"), completed: true)
        XCTAssertFalse(progress.satisfies(forCompletion: true, after: 0))
        progress.record(token: .string("workspace"), completed: false)
        progress.record(token: .string("workspace"), completed: false)
        XCTAssertEqual(progress.starts, 1)
        progress.record(token: .string("workspace"), completed: true)
        progress.record(token: .string("workspace"), completed: true)
        XCTAssertEqual(progress.completions, 1)
        XCTAssertFalse(progress.satisfies(forCompletion: true, after: 1))
    }
}
