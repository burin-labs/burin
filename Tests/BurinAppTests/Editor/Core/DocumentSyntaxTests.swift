import AcceptanceSupport
import AppKit
import XCTest
@testable import BurinApp

/// One syntax tree per document, parsed off the main thread, and never the
/// wrong colors.
@MainActor
final class DocumentSyntaxTests: XCTestCase {
    private let viewer = NSObject()

    override func setUp() async throws {
        ParseTimeRecorder.shared.setEnabled(false)
        ParseTimeRecorder.shared.setEnabled(true)
    }

    override func tearDown() async throws { ParseTimeRecorder.shared.setEnabled(false) }

    func testSwitchingBackToAFileParsesNothing() throws {
        let code = (1...400).map { "int value\($0) = \($0);" }.joined(separator: "\n")
        let window = try MountedEditorWindow(files: ["first.c": code, "second.c": "int other;\n"])
        defer { window.close() }
        window.settle(1)
        window.open("first.c")
        TestWait.until("the file parsed") { fullParses(of: code) > 0 }
        window.open("second.c")
        window.open("first.c")
        TestWait.until("its colors back") { window.textView.map { color(at: 0, in: $0) != nil } ?? false }
        XCTAssertEqual(fullParses(of: code), 1)
    }

    func testAnAnswerForOlderTextIsNotUsed() {
        // No time to wait at all, so every answer is a late one.
        let syntax = DocumentSyntax(longestWait: 0)
        let old = large("int", lines: 6_000)
        let new = "// a comment\n" + old
        var caughtUp = 0
        let updates = syntax.didCatchUp.sink { caughtUp += 1 }
        defer { updates.cancel() }
        let range = NSRange(location: 0, length: 40)
        XCTAssertNil(syntax.spans(for: old, language: "c", in: range, viewer: viewer))
        XCTAssertNil(syntax.spans(for: new, language: "c", in: range, viewer: viewer))
        TestWait.until("the old text parsed") { caughtUp == 1 }

        let expected = MultiLanguageHighlighter().spans(for: new, language: "c", in: range)
        syntax.longestWait = 30
        XCTAssertEqual(syntax.spans(for: new, language: "c", in: range, viewer: viewer), expected)
    }

    /// Typing keeps the old colors on screen until the new ones are there.
    func testColorsStayWhileNewOnesAreWorkedOut() {
        let syntax = DocumentSyntax(longestWait: 5)
        let slow = DocumentSyntax(longestWait: 0)
        let code = large("static int", lines: 6_000)
        _ = syntax.spans(for: code, language: "c", in: NSRange(location: 0, length: 1), viewer: viewer)
        let harness = EditorLargeFileHarness(content: code, language: "c", syntax: slow)
        harness.renderFirstScreen()
        harness.coordinator.applyHighlighting()
        XCTAssertNil(color(at: 0, in: harness.textView), "a parse this long finished in no time")
        TestWait.until("the first colors") { color(at: 0, in: harness.textView) != nil }

        harness.insert("x", at: 30)
        harness.coordinator.applyHighlighting()
        XCTAssertNotNil(color(at: 0, in: harness.textView), "the text lost its colors")
    }

    func testColorsAfterRandomEditsMatchAFullParse() async {
        var random = SeededGenerator(state: 20_261_231)
        for (language, start) in [("c", large("int", lines: 60)), ("md", "# Title\n\n```swift\nlet a = 1\n```\n\nsome *text*\n")] {
            let syntax = DocumentSyntax()
            let pieces = ["\"", "/* ", " */", "\n", "{", "}", "// ", "int x = 1;", "```", "`", "é", "🚀", "#"]
            let text = NSMutableString(string: start)
            for step in 1...150 {
                let place = text.rangeOfComposedCharacterSequences(for: NSRange(
                    location: Int.random(in: 0..<text.length, using: &random), length: 0
                ))
                let length = Bool.random(using: &random) ? 0 : min(Int.random(in: 1...8, using: &random), text.length - place.location)
                let range = text.rangeOfComposedCharacterSequences(for: NSRange(location: place.location, length: length))
                text.replaceCharacters(in: length == 0 ? NSRange(location: place.location, length: 0) : range, with: pieces.randomElement(using: &random) ?? "")
                let code = text as String
                let all = NSRange(location: 0, length: text.length)
                let kept = await syntax.spans(for: code, language: language, in: all)
                let fresh = MultiLanguageHighlighter().spans(for: code, language: language, in: all)
                let (one, other) = (roles(kept, in: all), roles(fresh, in: all))
                guard let place = zip(one, other).enumerated().first(where: { $0.element.0 != $0.element.1 })?.offset else { continue }
                XCTFail("\(language) after edit \(step) at \(place): \(String(describing: one[place])) for \(String(describing: other[place])) in:\n\(code)")
                break
            }
        }
    }

    func testOnlyTheTreesUsedLastAreKept() {
        // Room for two of the three hidden files.
        let memory = SyntaxTreeMemory(limit: 250_000)
        let files = (1...3).map { _ in DocumentSyntax(longestWait: 5) }
        let codes = (1...3).map { "int file\($0);\n" + String(repeating: "\n", count: 1_800 + $0) }
        let range = NSRange(location: 0, length: 5)
        for (syntax, code) in zip(files, codes) {
            autoreleasepool {
                let pane = NSObject()
                XCTAssertNotNil(syntax.spans(for: code, language: "c", in: range, viewer: pane))
                memory.didUse(syntax)
            }
        }
        memory.didUse(DocumentSyntax())
        for (syntax, code) in zip(files, codes) { _ = syntax.spans(for: code, language: "c", in: range, viewer: viewer) }
        XCTAssertEqual(codes.map(fullParses), [2, 1, 1])
    }

    // MARK: -

    /// The role of each character. Two spans with one role are the same as one.
    private func roles(_ spans: [SyntaxSpan], in range: NSRange) -> [TokenType?] {
        var roles = [TokenType?](repeating: nil, count: range.length)
        for span in spans { for index in span.range.location..<NSMaxRange(span.range) { roles[index] = span.token } }
        return roles
    }

    private func large(_ type: String, lines: Int) -> String {
        (1...lines).map { "\(type) value\($0) = compute(\($0), \"text\");" }.joined(separator: "\n")
    }

    private func fullParses(of code: String) -> Int {
        ParseTimeRecorder.shared.samples().count { $0.isFull && $0.byteCount == code.utf16.count * 2 }
    }

    private func color(at character: Int, in textView: NSTextView) -> NSColor? {
        textView.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: character, effectiveRange: nil) as? NSColor
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state ^ (state >> 29)
    }
}
