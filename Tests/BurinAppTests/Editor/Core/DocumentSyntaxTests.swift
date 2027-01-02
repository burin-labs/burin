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

    /// Going back and forth keeps the tree and the editor of the file on screen,
    /// and no others.
    func testSwitchingFilesLeavesNothingBehind() throws {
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
        TestWait.until("the editors that were left freed", lastSeen: "\(texts.count { $0() != nil })") {
            autoreleasepool { texts.dropLast().allSatisfy { $0() == nil } }
        }

        let documents = window.services.documents.all
        let hidden = try XCTUnwrap(documents[window.path("second.c")]).syntax
        TestWait.until("the hidden file's tree freed") { !self.hasTree(hidden) }
        let tree = FreeingThread()
        let isWatched = MutexBox(initialState: false)
        try XCTUnwrap(documents[window.path("first.c")]).syntax.inspectTree { owner in
            if let owner { tree.watch(owner) }
            isWatched.withLock { $0 = owner != nil }
        }
        TestWait.until("the tree of the file on screen") { isWatched.withLock { $0 } }
        XCTAssertNil(tree.wasMain.withLock { $0 }, "the file on screen lost its tree")
        for _ in codes {
            NotificationCenter.default.post(name: .closeTab, object: nil)
            window.settle(0.5)
        }
        TestWait.until("the tree of the closed file freed") { tree.wasMain.withLock { $0 } != nil }
        XCTAssertEqual(tree.wasMain.withLock { $0 }, false, "freeing a tree held up the main thread")
    }

    /// A pass that was already on its way must not bring the tree back.
    func testAnEditorThatIsGoneAsksForNoColors() throws {
        let window = try MountedEditorWindow(files: ["first.c": large("int", lines: 300), "second.c": large("long", lines: 300)])
        defer { window.close() }
        window.settle(1)
        window.open("first.c")
        let textView = try XCTUnwrap(window.textView)
        let gone = try XCTUnwrap(textView.editorCoordinator)
        TestWait.until("the first file's tree") { hasTree(gone.syntax) }
        window.open("second.c")
        TestWait.until("the first file's tree freed") { !hasTree(gone.syntax) }
        gone.syntax.didCatchUp.send()
        XCTAssertFalse(hasTree(gone.syntax), "late colors brought the tree back")
        gone.invalidateHighlighting()
        gone.applyHighlighting()
        XCTAssertFalse(hasTree(gone.syntax), "a late pass brought the tree back")
        XCTAssertNotNil(gone.textView, "the passes had no text to color")
    }

    func testATreeLastsUntilTheLastWindowWithItsFileCloses() throws {
        let window = try MountedEditorWindow(files: ["both.c": large("long", lines: 300)])
        defer { window.close() }
        window.settle(1)
        let other = try MountedEditorWindow(beside: window)
        defer { other.close() }
        other.settle(1)
        window.open("both.c")
        other.open("both.c")
        TestWait.until("the file in both windows") { window.textView != nil && other.textView != nil }
        let syntax = try XCTUnwrap(window.services.documents.all[window.path("both.c")]).syntax
        XCTAssertTrue(try other.services.documents.open(window.path("both.c")).syntax === syntax)
        TestWait.until("the tree") { hasTree(syntax) }
        window.closeKeepingFiles()
        waitForHiddenTime(1)
        XCTAssertTrue(hasTree(syntax), "the other window lost its tree")
        other.closeKeepingFiles()
        TestWait.until("the closed windows' tree freed") { !hasTree(syntax) }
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
            let syntax = DocumentSyntax(longestWait: 30)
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
                _ = syntax.spans(for: code, language: language, in: all, viewer: viewer)
                await syntax.settle()
                let kept = syntax.spans(for: code, language: language, in: all, viewer: viewer) ?? []
                let fresh = MultiLanguageHighlighter().spans(for: code, language: language, in: all)
                let (one, other) = (roles(kept, in: all), roles(fresh, in: all))
                guard let place = zip(one, other).enumerated().first(where: { $0.element.0 != $0.element.1 })?.offset else { continue }
                XCTFail("\(language) after edit \(step) at \(place): \(String(describing: one[place])) for \(String(describing: other[place])) in:\n\(code)")
                break
            }
        }
    }

    /// Typing in a file with other languages in it parses only what changed.
    /// When it stops, text taken out of a code fence loses the code's colors.
    func testColorsInMarkdownSettleWhenTypingPauses() {
        let syntax = DocumentSyntax(longestWait: 30)
        let fence = "```swift\nlet number = 1\n```\n"
        let words = (1...200).map { "Line \($0) of the text.\n" }.joined()
        let range = NSRange(location: 0, length: 40)
        var code = fence + words
        XCTAssertNotNil(syntax.spans(for: code, language: "md", in: range, viewer: viewer))
        var updates = 0
        let settled = syntax.didCatchUp.sink { updates += 1 }
        defer { settled.cancel() }
        var typed: [String] = []
        for _ in 1...5 {
            code += "x"
            typed.append(code)
            XCTAssertNotNil(syntax.spans(for: code, language: "md", in: range, viewer: viewer))
        }
        XCTAssertEqual(typed.map(fullParses), [0, 0, 0, 0, 0], "a key parsed the whole file")

        code = "let number = 1\n" + words
        _ = syntax.spans(for: code, language: "md", in: range, viewer: viewer)
        TestWait.until("the whole file parsed again") { fullParses(of: code) > 0 && updates > 0 }
        XCTAssertEqual(
            syntax.spans(for: code, language: "md", in: range, viewer: viewer),
            MultiLanguageHighlighter().spans(for: code, language: "md", in: range)
        )
    }

    /// A full parse whose own colors counted as doubtful would start the next
    /// one, for as long as the file is open.
    func testOneFullParseFollowsAPauseAndThenNoMore() {
        let range = NSRange(location: 0, length: 40)
        for (language, start) in [
            ("md", "```swift\nlet first = 1\n```\n" + String(repeating: "Some *text*.\n", count: 20)),
            ("php", "<p>Row</p>\n<?php $value = call(1); ?>\n" + String(repeating: "<b>text</b>\n", count: 20)),
            ("html", "<p>Row</p>\n<script>\nlet value = 1;\n</script>\n" + String(repeating: "<b>text</b>\n", count: 20))
        ] {
            let syntax = DocumentSyntax(longestWait: 30, pause: 0.01)
            XCTAssertNotNil(syntax.spans(for: start, language: language, in: range, viewer: viewer))
            let code = start + "x"
            XCTAssertNotNil(syntax.spans(for: code, language: language, in: range, viewer: viewer))
            TestWait.until("the full parse, \(language)") { fullParses(of: code) > 0 }
            // Each turn is as long as the pause, so another parse would show.
            XCTAssertEqual(TestWait.steady("the number of full parses", turns: 30) { fullParses(of: code) }, 1, language)
        }
    }

    /// Typing that resumes during the full parse after a pause gets its colors
    /// at once.
    func testAKeyDoesNotWaitForTheFullParseAfterAPause() async {
        let parses = DispatchQueue(label: "full parses")
        let syntax = DocumentSyntax(longestWait: 30, pause: 60, fullParses: parses)
        let start = (1...6_000).map { "## Part \($0)\n\nSome *text* here.\n```swift\nlet value\($0) = 1\n```\n" }.joined()
        let range = NSRange(location: 0, length: 60)
        _ = syntax.spans(for: start, language: "md", in: range, viewer: viewer)
        let paused = "x" + start
        _ = syntax.spans(for: paused, language: "md", in: range, viewer: viewer)
        XCTAssertEqual(fullParses(of: paused), 0)
        // The parse follows `isDue` on its queue, so then it has begun.
        let isDue = MutexBox(initialState: false)
        parses.suspend()
        parses.async { isDue.withLock { $0 = true } }
        let full = Task { @MainActor in await syntax.settle() }
        await Task.yield()
        _ = hasTree(syntax)
        parses.resume()
        while !isDue.withLock({ $0 }) { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(5))
        let resumed = "x" + paused
        XCTAssertNotNil(syntax.spans(for: resumed, language: "md", in: range, viewer: viewer))
        XCTAssertEqual(fullParses(of: paused), 0, "the key waited for the full parse")
        await full.value
        XCTAssertEqual(fullParses(of: paused), 1, "there was no full parse to wait for")
        // The tree of the older text must not have replaced the newer one.
        XCTAssertEqual(
            syntax.spans(for: resumed, language: "md", in: range, viewer: viewer),
            MultiLanguageHighlighter().spans(for: resumed, language: "md", in: range)
        )
    }

    /// Typing with short pauses must not leave a full parse behind for each, and
    /// closing the file must leave none.
    func testFullParsesDoNotPileUp() async {
        let held = DispatchQueue(label: "full parses")
        var syntax: DocumentSyntax? = DocumentSyntax(longestWait: 30, pause: 0.01, fullParses: held)
        let range = NSRange(location: 0, length: 40)
        var code = "```swift\nlet first = 1\n```\n" + String(repeating: "Some *text*.\n", count: 20)
        _ = syntax?.spans(for: code, language: "md", in: range, viewer: viewer)
        func typeWithPauses() async -> [String] {
            var typed: [String] = []
            for _ in 1...5 {
                code += "x"
                typed.append(code)
                _ = syntax?.spans(for: code, language: "md", in: range, viewer: viewer)
                // Long enough for the pause to end and its full parse to be due.
                try? await Task.sleep(for: .milliseconds(60))
            }
            return typed
        }
        held.suspend()
        var typed = await typeWithPauses()
        held.resume()
        await syntax?.settle()
        XCTAssertEqual(typed.map(fullParses), [0, 0, 0, 0, 1])

        held.suspend()
        typed = await typeWithPauses()
        weak let closed = syntax
        syntax = nil
        XCTAssertNil(closed)
        // Freeing the tree runs on the file's own queue, before this does.
        try? await Task.sleep(for: .milliseconds(200))
        held.resume()
        held.sync {}
        XCTAssertEqual(typed.map(fullParses), [0, 0, 0, 0, 0], "a closed file was parsed")
    }

    /// Once an answer came too late, the next key does not wait for its own.
    func testASlowFileDoesNotHoldUpEveryKey() {
        let syntax = DocumentSyntax(longestWait: 0)
        var code = large("int", lines: 20_000)
        let range = NSRange(location: 0, length: 4_000)
        var caughtUp = 0
        let updates = syntax.didCatchUp.sink { caughtUp += 1 }
        defer { updates.cancel() }
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertNil(syntax.spans(for: code, language: "c", in: range, viewer: viewer))
        TestWait.until("the first colors") { caughtUp == 1 }
        // Less than the whole file took, and far more than one key takes.
        syntax.longestWait = (ProcessInfo.processInfo.systemUptime - start) / 2
        code = "x" + code
        XCTAssertNil(syntax.spans(for: code, language: "c", in: range, viewer: viewer), "waited although the last answer was slow")
        TestWait.until("the colors of the edit") { caughtUp == 2 }
        // What is ready is handed over at once, or panes would ask forever.
        syntax.longestWait = 30
        XCTAssertNotNil(syntax.spans(for: code, language: "c", in: range, viewer: viewer))
    }

    /// An editor asks again when its colors came too late. It gets those, and the
    /// asking ends, also when the parser is late every time.
    func testColorsThatAreAlwaysLateAreShown() {
        let syntax = DocumentSyntax(longestWait: 0)
        let code = large("int", lines: 6_000)
        let range = NSRange(location: 100_000, length: 4_000)
        var questions = 0
        var colors: [SyntaxSpan]?
        func ask() {
            questions += 1
            colors = syntax.spans(for: code, language: "c", in: range, viewer: viewer)
        }
        let updates = syntax.didCatchUp.sink { ask() }
        defer { updates.cancel() }
        ask()
        XCTAssertNil(colors, "a parse this long finished in no time")
        TestWait.until("a second question") { questions >= 2 }
        XCTAssertEqual(colors, MultiLanguageHighlighter().spans(for: code, language: "c", in: range))
        // Another answer under way would be there after this.
        XCTAssertTrue(hasTree(syntax))
        TestWait.oneTurn()
        XCTAssertEqual(questions, 2)
    }

    /// The minimap reads far more text than an editor and must let it go first.
    func testTheMinimapDoesNotHoldUpTheEditor() async {
        let syntax = DocumentSyntax(longestWait: 30)
        let code = large("int", lines: 3_000)
        let all = NSRange(location: 0, length: code.utf16.count)
        let first = NSRange(location: 0, length: 400)
        XCTAssertNotNil(syntax.spans(for: code, language: "c", in: first, viewer: viewer))
        let minimap = Task { @MainActor in await syntax.spans(for: code, language: "c", in: all) }
        await Task.yield()
        XCTAssertNotNil(syntax.spans(for: "x" + code, language: "c", in: first, viewer: viewer))
        let spans = await minimap.value
        XCTAssertNil(spans, "the minimap went on with an older text")
    }

    func testATreeLastsAsLongAsAnEditorShowsItsFile() {
        let syntax = DocumentSyntax(longestWait: 30, hiddenTime: 0.05)
        let code = large("int", lines: 300)
        let panes = [NSObject(), NSObject()]
        func show(in pane: NSObject) {
            XCTAssertNotNil(syntax.spans(for: code, language: "c", in: NSRange(location: 0, length: 5), viewer: pane))
        }
        panes.forEach(show)
        syntax.removeViewer(panes[0])
        waitForHiddenTime(0.05)
        XCTAssertTrue(hasTree(syntax), "the other pane lost its colors' tree")
        // Closed and opened again at once. The new editor has asked for no colors yet.
        syntax.removeViewer(panes[1])
        syntax.prepare(code, language: "c", viewer: panes[0])
        waitForHiddenTime(0.05)
        XCTAssertTrue(hasTree(syntax), "the file shown again lost its tree")
        XCTAssertEqual(fullParses(of: code), 1)
        syntax.removeViewer(panes[0])
        TestWait.until("the hidden file's tree freed") { !self.hasTree(syntax) }
    }

    /// A tab shown again at once has its colors even when the parser has no time
    /// for it. They belong to one text and to the part that was shown.
    func testAFileShownAgainAtOnceHasItsColors() {
        let syntax = DocumentSyntax(longestWait: 30, pause: 0.01)
        let code = large("int", lines: 6_000)
        let far = NSRange(location: 100_000, length: 4_000)
        let expected = syntax.spans(for: code, language: "c", in: far, viewer: viewer)
        XCTAssertEqual(expected?.isEmpty, false)
        syntax.removeViewer(viewer)

        syntax.longestWait = 0
        var caughtUp = 0
        let updates = syntax.didCatchUp.sink { caughtUp += 1 }
        defer { updates.cancel() }
        func spans(_ text: String, _ range: NSRange) -> [SyntaxSpan]? {
            syntax.spans(for: text, language: "c", in: range, viewer: viewer)
        }
        XCTAssertEqual(spans(code, far), expected)
        XCTAssertNil(spans(code, NSRange(location: 99_999, length: 4_000)), "a part of them is not enough: the rest would lose its own")
        XCTAssertNil(spans("x" + code, far), "the colors of another text")
        TestWait.until("the colors asked for") { caughtUp == 1 }

        // The text changes while the file is hidden.
        let changed = "// " + code
        XCTAssertNil(spans(changed, far), "the colors of the older text")
        TestWait.until("the colors of the newer text") { caughtUp >= 2 }
        XCTAssertNil(spans(code, far), "the colors of the newer text")
    }

    /// A file that was hidden for a while comes back in its last colors, not
    /// in none, and is right again once it has been parsed.
    func testADroppedFileComesBackInItsLastColors() {
        let syntax = DocumentSyntax(longestWait: 30)
        let code = large("int", lines: 6_000)
        let far = NSRange(location: 100_000, length: 4_000)
        var expected: [SyntaxSpan]?
        autoreleasepool {
            let pane = NSObject()
            expected = syntax.spans(for: code, language: "c", in: far, viewer: pane)
        }
        syntax.freeTree()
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

    /// Set after the syntax sets its own timer, so it ends later.
    private func waitForHiddenTime(_ time: TimeInterval) {
        var isOver = false
        DispatchQueue.main.asyncAfter(deadline: .now() + time) { isOver = true }
        TestWait.until("the hidden time over") { isOver }
    }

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
