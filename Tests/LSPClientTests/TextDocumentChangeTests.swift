import LanguageServerProtocol
import XCTest
@testable import LSPClient

/// A wrong range leaves the server with other text than the editor, and every
/// answer after it is about the wrong place.
final class TextDocumentChangeTests: XCTestCase {
    func testTheEditTurnsTheOldTextIntoTheNew() {
        var random = SystemRandomNumberGenerator()
        let pieces = ["a", "aa", "\n", "\r\n", "é", "è", "👍", "👎", "日", "x\ny", "e\u{301}", " "]
        for _ in 0..<20_000 {
            func text(_ count: Int) -> String {
                (0..<count).map { _ in pieces.randomElement(using: &random)! }.joined()
            }
            let head = text(Int.random(in: 0...6, using: &random))
            let tail = text(Int.random(in: 0...6, using: &random))
            let old = head + text(Int.random(in: 0...4, using: &random)) + tail
            let new = head + text(Int.random(in: 0...4, using: &random)) + tail
            let change = TextDocumentChange.event(from: old, to: new)
            XCTAssertEqual(Array(apply(change, to: old).utf8), Array(new.utf8), "\(old.debugDescription) to \(new.debugDescription): \(change)")
        }
    }

    func testAnAccentStoredAnotherWayIsAChange() {
        XCTAssertEqual("\u{E9}", "e\u{301}", "Swift calls these equal")
        XCTAssertFalse("\u{E9}".isSameText(as: "e\u{301}"))
        XCTAssertTrue("👍 a".isSameText(as: "👍 a"))
        XCTAssertTrue("".isSameText(as: ""))
        XCTAssertFalse("".isSameText(as: "a"))
        XCTAssertEqual(TextDifference.replacement(from: "👍\u{E9}b", to: "👍e\u{301}b")?.range, NSRange(location: 2, length: 1))
    }

    func testAKeySendsOnlyThatKey() {
        let lines = String(repeating: "let é = 1\n", count: 1000)
        let change = TextDocumentChange.event(from: lines + "end", to: lines + "👍end")
        XCTAssertEqual(change.text, "👍")
        XCTAssertEqual(change.range, Position(line: 1000, utf16index: 0)..<Position(line: 1000, utf16index: 0))
    }

    func testSendsTheFullTextWhenARangeWouldBeUnclear() {
        XCTAssertNil(TextDocumentChange.event(from: "a\rb", to: "a\rbc").range, "a CR alone")
        let same = TextDocumentChange.event(from: "same", to: "same")
        XCTAssertNil(same.range)
        XCTAssertEqual(same.text, "same")
    }

    /// Counts lines and UTF-16 units the slow way, as a server would.
    private func apply(_ change: TextDocumentContentChangeEvent, to old: String) -> String {
        guard let range = change.range else { return change.text }
        let units = Array(old.utf16)
        func offset(_ position: Position) -> Int {
            var line = 0
            var index = 0
            while line < position.line { if units[index] == 10 { line += 1 }; index += 1 }
            return index + position.utf16index
        }
        let text = Array(units[..<offset(range.lowerBound)]) + Array(change.text.utf16) + Array(units[offset(range.upperBound)...])
        return String(decoding: text, as: UTF16.self)
    }
}
