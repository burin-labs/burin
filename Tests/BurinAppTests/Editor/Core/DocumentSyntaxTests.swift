import AcceptanceSupport
import AppKit
import BurinCore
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

    /// Going back and forth keeps one tree for each open file and one editor in
    /// all. Closing the files gives the trees back.
    func testSwitchingFilesParsesNothingAgainAndLeavesNothingBehind() throws {
        let codes = ["first.c": large("int", lines: 400), "second.c": large("long", lines: 300)]
        let window = try MountedEditorWindow(files: codes)
        defer { window.close() }
        window.settle(1)
        var texts: [() -> NSTextStorage?] = []
        for name in ["first.c", "second.c", "first.c", "second.c", "first.c", "second.c", "first.c"] {
            window.open(name)
            TestWait.until("the colors of \(name)") { window.textView.map { color(at: 0, in: $0) != nil } ?? false }
            autoreleasepool {
                weak let text = window.textView?.textStorage
                texts.append { text }
            }
        }
        XCTAssertEqual(codes.values.map(fullParses), [1, 1])
        TestWait.until("the editors that were left freed", lastSeen: "\(texts.count { $0() != nil })") {
            autoreleasepool { texts.dropLast().allSatisfy { $0() == nil } }
        }

        let trees = codes.keys.compactMap { name in
            window.services.documents.all[window.path(name)].map { document in
                let tree = FreeingThread()
                let isWatched = MutexBox(initialState: false)
                document.syntax.inspectTree { owner in
                    if let owner { tree.watch(owner) }
                    isWatched.withLock { $0 = owner != nil }
                }
                TestWait.until("the tree of \(name)") { isWatched.withLock { $0 } }
                return tree
            }
        }
        XCTAssertEqual(trees.count, 2)
        XCTAssertEqual(trees.map { $0.wasMain.withLock { $0 } }, [nil, nil], "an open file lost its tree")
        for _ in codes {
            NotificationCenter.default.post(name: .closeTab, object: nil)
            window.settle(0.5)
        }
        TestWait.until("the trees of closed files freed") { trees.allSatisfy { $0.wasMain.withLock { $0 } != nil } }
        XCTAssertEqual(trees.map { $0.wasMain.withLock { $0 } }, [false, false], "freeing a tree held up the main thread")
    }

    func testClosingAWindowFreesTheTreesOnlyItShowed() throws {
        let window = try MountedEditorWindow(files: ["only.c": large("int", lines: 300), "both.c": large("long", lines: 300)])
        let other = try MountedEditorWindow(beside: window)
        defer { window.close(); other.close() }
        window.settle(1)
        window.open("only.c")
        window.open("both.c")
        other.settle(1)
        let trees = try ["only.c", "both.c"].map { name in
            try XCTUnwrap(window.services.documents.all[window.path(name)]).syntax
        }
        let both = try other.services.documents.open(window.path("both.c"))
        XCTAssertTrue(both.syntax === trees[1])
        for (name, tree) in zip(["only.c", "both.c"], trees) { TestWait.until("the tree of \(name)") { hasTree(tree) } }
        window.closeKeepingFiles()
        TestWait.until("the closed window's tree freed") { !hasTree(trees[0]) }
        XCTAssertTrue(hasTree(trees[1]), "the other window lost its tree")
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
        let files = (1...3).map { _ in DocumentSyntax(longestWait: 30) }
        let codes = (1...3).map { "int file\($0);\n" + String(repeating: "\n", count: 1_800 + $0) }
        let range = NSRange(location: 0, length: 5)
        func show() {
            for (syntax, code) in zip(files, codes) {
                autoreleasepool {
                    let pane = NSObject()
                    XCTAssertNotNil(syntax.spans(for: code, language: "c", in: range, viewer: pane))
                    memory.add(syntax)
                }
            }
        }
        show()
        memory.trim(to: 250_000)
        show()
        TestWait.until("the dropped tree back") { fullParses(of: codes[0]) == 2 }
        XCTAssertEqual(codes.map(fullParses), [2, 1, 1])
        // What macOS asks for when memory runs out.
        memory.trim(to: 0)
        show()
        TestWait.until("every tree back") { codes.map(fullParses) == [3, 2, 2] }
    }

    /// A hidden file whose tree had to go comes back in its last colors, not
    /// in none, and is right again once it has been parsed.
    func testADroppedFileComesBackInItsLastColors() {
        let memory = SyntaxTreeMemory(limit: 0)
        let syntax = DocumentSyntax(longestWait: 30)
        let code = large("int", lines: 6_000)
        let far = NSRange(location: 100_000, length: 4_000)
        var expected: [SyntaxSpan]?
        autoreleasepool {
            let pane = NSObject()
            expected = syntax.spans(for: code, language: "c", in: far, viewer: pane)
            memory.add(syntax)
        }
        memory.trim(to: 0)
        let isGone = MutexBox(initialState: false)
        syntax.inspectTree { tree in isGone.withLock { $0 = tree == nil } }
        TestWait.until("the tree dropped") { isGone.withLock { $0 } }
        TestWait.oneTurn()

        syntax.longestWait = 0
        var caughtUp = 0
        let updates = syntax.didCatchUp.sink { caughtUp += 1 }
        defer { updates.cancel() }
        XCTAssertEqual(syntax.spans(for: code, language: "c", in: far, viewer: viewer), expected)
        XCTAssertEqual(syntax.spans(for: code, language: "c", in: NSRange(location: 0, length: 3), viewer: viewer)?.first?.token, .type)
        XCTAssertNil(syntax.spans(for: "x" + code, language: "c", in: far, viewer: viewer), "colors of another text")
        TestWait.until("the file parsed again") { caughtUp == 1 }
        XCTAssertEqual(fullParses(of: code), 2)
    }

    // MARK: -

    private func hasTree(_ syntax: DocumentSyntax) -> Bool {
        let answer = MutexBox<Bool?>(initialState: nil)
        syntax.inspectTree { tree in answer.withLock { $0 = tree != nil } }
        TestWait.until("the tree's queue") { answer.withLock { $0 } != nil }
        return answer.withLock { $0 } == true
    }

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
