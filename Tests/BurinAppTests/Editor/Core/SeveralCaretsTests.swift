import AcceptanceSupport
import AppKit
import SwiftUI
import XCTest
@testable import BurinApp

/// Typing at several places at once, in the real text view.
/// The window is never shown; it only gives the text view a responder chain.
@MainActor
final class SeveralCaretsTests: XCTestCase {
    private var window: NSWindow!
    private var hosting: NSHostingView<NativeCodeEditorView>!
    private var textView: NativeEditorTextView!
    private var document: DocumentModel!

    override func tearDown() async throws {
        document?.stopWatching()
        window?.close()
        (window, hosting, textView) = (nil, nil, nil)
        document = nil
    }

    func testEveryLetterGoesToEveryPlace() throws {
        try open("foo one\nfoo two\nfoo three\n", file: "Makefile")
        textView.setSelectedRange(NSRange(location: 1, length: 0))
        perform(.selectAllOccurrences)
        type("bar")
        XCTAssertEqual(textView.string, "bar one\nbar two\nbar three\n")
        XCTAssertEqual(document.content, textView.string)

        textView.deleteBackward(nil)
        textView.deleteBackward(nil)
        XCTAssertEqual(textView.string, "b one\nb two\nb three\n")
        textView.deleteForward(nil)
        XCTAssertEqual(textView.string, "bone\nbtwo\nbthree\n")
        textView.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(textView.string, "b\tone\nb\ttwo\nb\tthree\n")
        textView.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(textView.string, "b\t\none\nb\t\ntwo\nb\t\nthree\n")
        XCTAssertEqual(carets, [3, 10, 17])
        XCTAssertEqual(document.content, textView.string)

        // Each key was one step.
        let key = textView.string
        textView.undo(nil)
        XCTAssertEqual(textView.string, "b\tone\nb\ttwo\nb\tthree\n")
        textView.redo(nil)
        XCTAssertEqual(textView.string, key)
    }

    /// The same keys make the same steps at one caret and at three, and every caret comes back.
    func testAWordIsOneStepAtOneCaretAndAtSeveral() throws {
        let start = "one\ntwo\nsix\n"
        for places in [[3], [3, 7, 11]] {
            try open(start, file: "a.swift")
            document.undoManager.removeAllActions()
            textView.setBurinSelectedRanges(places.map { NSRange(location: $0, length: 0) })
            func text(_ added: String, oneLetterBack: String) -> String {
                places.reversed().reduce(into: start) { text, place in
                    text.insert(contentsOf: added, at: text.index(text.startIndex, offsetBy: place))
                    text.insert(contentsOf: oneLetterBack, at: text.index(text.startIndex, offsetBy: place - 1))
                }
            }
            var steps = [(text: start, carets: places)]
            func step(_ keys: () throws -> Void, _ added: String, oneLetterBack: String = "") throws {
                try keys()
                XCTAssertEqual(textView.string, text(added, oneLetterBack: oneLetterBack))
                steps.append((textView.string, carets))
                XCTAssertEqual(carets.count, places.count, added)
            }
            func move(_ distance: Int) {
                textView.setBurinSelectedRanges(textView.burinSelectedRanges.map { NSRange(location: $0.location + distance, length: 0) })
            }
            try step({ try press("abcd") }, "abcd")
            try step({ for _ in 0..<3 { textView.deleteBackward(nil) } }, "a")
            try step({ try press("(b)c") }, "a(b)c")
            // To a letter before the word. Inside it, one caret goes on with the same step.
            move(-"a(b)c".count - 1)
            steps[steps.count - 1].carets = carets
            try step({ try press("xy") }, "a(b)c", oneLetterBack: "xy")
            XCTAssertEqual(document.content, textView.string)

            for step in steps.dropLast().reversed() {
                textView.undo(nil)
                XCTAssertEqual(textView.string, step.text)
                if places.count > 1 { XCTAssertEqual(carets, step.carets, step.text) }
                XCTAssertEqual(textView.extraCarets.count, places.count - 1, step.text)
            }
            XCTAssertFalse(document.undoManager.canUndo)
            for step in steps.dropFirst() {
                textView.redo(nil)
                XCTAssertEqual(textView.string, step.text)
                XCTAssertEqual(textView.extraCarets.count, places.count - 1, step.text)
            }
            XCTAssertEqual(carets, steps.last?.carets)
            try press("z")
            textView.undo(nil)
            XCTAssertEqual(textView.string, steps.last?.text, "typing after a redo is a step of its own")
        }
    }

    func testUndoSelectsAgainWhatWasTypedOver() throws {
        try open("foo one\nfoo two\n")
        let words = [NSRange(location: 0, length: 3), NSRange(location: 8, length: 3)]
        textView.setBurinSelectedRanges(words)
        try press("bar")
        textView.undo(nil)
        XCTAssertEqual(textView.string, "foo one\nfoo two\n")
        XCTAssertEqual(textView.burinSelectedRanges, words)
    }

    /// An agent's change in between is a step of its own, and undo keeps to the order.
    func testAnOutsideChangeEndsTheWord() throws {
        try open("one\ntwo\n")
        textView.setBurinSelectedRanges([NSRange(location: 3, length: 0), NSRange(location: 7, length: 0)])
        try press("a")
        document.change(to: "new\n" + document.content, basedOn: document.content)
        try press("b")
        for expected in ["new\nonea\ntwoa\n", "onea\ntwoa\n", "one\ntwo\n"] {
            textView.undo(nil)
            XCTAssertEqual(textView.string, expected)
        }
        XCTAssertEqual(carets, [3, 7])
    }

    func testCaretsAboveAndBelow() throws {
        try open("one\ntwo\nthree\n")
        textView.setSelectedRange(NSRange(location: 5, length: 0))
        perform(.addCursorBelow)
        perform(.addCursorAbove)
        XCTAssertEqual(carets, [1, 5, 9])
        type("ab")
        XCTAssertEqual(textView.string, "oabne\ntabwo\ntabhree\n")

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("1\n2\n3", forType: .string)
        XCTAssertEqual(textView.editorCoordinator?.pasteAtSelections(in: textView, from: pasteboard), true)
        XCTAssertEqual(textView.string, "oab1ne\ntab2wo\ntab3hree\n")
        pasteboard.clearContents()
        pasteboard.setString("-", forType: .string)
        XCTAssertEqual(textView.editorCoordinator?.pasteAtSelections(in: textView, from: pasteboard), true)
        XCTAssertEqual(textView.string, "oab1-ne\ntab2-wo\ntab3-hree\n")
    }

    func testACaretBelowDoesNotLandInsideAnEmoji() throws {
        try open("abc\n😀c\n")
        textView.setSelectedRange(NSRange(location: 1, length: 0))
        perform(.addCursorBelow)
        try press("x")
        XCTAssertEqual(textView.string, "axbc\nx😀c\n")
        textView.undo(nil)
        XCTAssertEqual(textView.string, "abc\n😀c\n")
        textView.setBurinSelectedRanges([NSRange(location: 2, length: 0), NSRange(location: NSNotFound, length: 5)])
        XCTAssertEqual(carets, [2, 8], "a place past the end is the end")
    }

    /// A caret that has nothing to delete stays where it is.
    func testNoCaretIsLostWhileDeleting() throws {
        try open("ab\n\nab\n")
        textView.setBurinSelectedRanges([NSRange(location: 0, length: 2), NSRange(location: 3, length: 0), NSRange(location: 4, length: 2)])
        textView.deleteBackward(nil)
        XCTAssertEqual(textView.string, "\n\n\n")
        type("xy")
        XCTAssertEqual(textView.string, "xy\nxy\nxy\n")
        textView.setBurinSelectedRanges([NSRange(location: 0, length: 0), NSRange(location: 4, length: 0)])
        textView.deleteBackward(nil)
        type("z")
        XCTAssertEqual(textView.string, "zxy\nzy\nxy\n")
    }

    func testEscapeAClickAndAnArrowKeyLeaveOneCaret() throws {
        try open("one\ntwo\nthree\n")
        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53
        ))
        for (name, leave) in [
            ("escape", { self.textView.keyDown(with: escape) }),
            ("click", { self.textView.setSelectedRange(NSRange(location: 2, length: 0)) }),
            ("arrow", { self.textView.moveRight(nil) })
        ] as [(String, () -> Void)] {
            textView.setBurinSelectedRanges([NSRange(location: 1, length: 0), NSRange(location: 5, length: 0)])
            XCTAssertEqual(textView.extraCarets.count, 1, name)
            leave()
            XCTAssertEqual(carets.count, 1, name)
            XCTAssertTrue(textView.extraCarets.isEmpty, name)
            XCTAssertEqual(textView.subviews.filter { $0 is NSTextInsertionIndicator }.count, 0, name)
        }
    }

    func testTabUsesTheIndentOfTheFile() throws {
        for (file, text, expected, why) in [
            ("a.swift", "a\n  b\n|c\n", "a\n  b\n  |c\n", "two spaces"),
            ("a.swift", "a\n    b\na\n    b\n      |c\n", "a\n    b\na\n    b\n        |c\n", "to the next step"),
            ("a.swift", "a\n  b\nlet c =|\n", "a\n  b\nlet c =  |\n", "after text"),
            ("a.go", "a\n\tb\n|c\n", "a\n\tb\n\t|c\n", "a file with tabs"),
            ("Makefile", "all:\n|a\n  b\n", "all:\n\t|a\n  b\n", "a Makefile"),
            ("a.tsv", "a|\n", "a\t|\n", "a table"),
            ("a.go", "a\n|b\n", "a\n\t|b\n", "a new Go file")
        ] {
            try open(text.replacingOccurrences(of: "|", with: ""), file: file)
            textView.setSelectedRange(NSRange(location: (text as NSString).range(of: "|").location, length: 0))
            let before = textView.string
            textView.doCommand(by: #selector(NSResponder.insertTab(_:)))
            XCTAssertEqual(textView.string, expected.replacingOccurrences(of: "|", with: ""), why)
            XCTAssertEqual(carets, [(expected as NSString).range(of: "|").location], why)
            textView.undo(nil)
            XCTAssertEqual(textView.string, before, "one step, \(why)")
        }

        try open("a\n  b\na\n  b\n c\n", file: "a.swift")
        textView.setBurinSelectedRanges([NSRange(location: 0, length: 0), NSRange(location: 13, length: 0)])
        textView.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(textView.string, "  a\n  b\na\n  b\n  c\n", "each caret to its own next step")

        try open("all:\n\ta\n  b\n  c\n", file: "Makefile")
        textView.selectAll(nil)
        perform(.outdentLines)
        XCTAssertEqual(textView.string, "all:\na\nb\nc\n", "spaces go too where Tab adds a tab character")
    }

    func testReturnKeepsTheIndent() throws {
        for (file, text, expected, caret) in [
            ("a.swift", "    let a = 1|", "    let a = 1\n    |", "keeps it"),
            ("a.swift", "  if a {|\n    b\n  }\n", "  if a {\n    |\n    b\n  }\n", "a step further"),
            ("a.swift", "  f {|}\n    b\n", "  f {\n    |\n  }\n    b\n", "between a pair"),
            ("a.go", "\tif a {|}\n\t\tb\n", "\tif a {\n\t\t|\n\t}\n\t\tb\n", "with tabs"),
            ("a.go", "func a() {|}\n", "func a() {\n\t|\n}\n", "a new Go file"),
            ("a.py", "  if a:|\n    b\n", "  if a:\n    |\n    b\n", "Python"),
            ("a.swift", "  case a:|\n    b\n", "  case a:\n  |\n    b\n", "not Python"),
            ("a.txt", "  one (|)", "  one (\n  |)", "plain text"),
            ("a.md", "  - one:|", "  - one:\n  |", "Markdown"),
            ("a.swift", "ab  |cd\n", "ab  \n|cd\n", "no indent")
        ] {
            try open(text.replacingOccurrences(of: "|", with: ""), file: file)
            textView.setSelectedRange(NSRange(location: (text as NSString).range(of: "|").location, length: 0))
            let before = textView.string
            textView.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            XCTAssertEqual(textView.string, expected.replacingOccurrences(of: "|", with: ""), caret)
            XCTAssertEqual(carets, [(expected as NSString).range(of: "|").location], caret)
            textView.undo(nil)
            XCTAssertEqual(textView.string, before, "one step, \(caret)")
        }

        try open("  a {}\n  b {}\n    c\n", file: "a.swift")
        textView.setBurinSelectedRanges([NSRange(location: 5, length: 0), NSRange(location: 12, length: 0)])
        textView.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        type("xy")
        XCTAssertEqual(textView.string, "  a {\n    xy\n  }\n  b {\n    xy\n  }\n    c\n")
    }

    /// `|` is the caret, or both ends of the selection. `<` is Delete.
    func testBracketsAndQuotesComeInPairs() throws {
        let long = String(repeating: "a ", count: 5001)
        for (file, text, keys, expected, why) in [
            ("a.js", "\(long)|", "(", "\(long)(|", "a very long line"),
            ("a.swift", "f|", "(", "f(|)", "a pair"),
            ("a.swift", "f|", "(a)", "f(a)|", "steps over the closing one"),
            ("a.swift", "f((a|)", ")", "f((a)|)", "the line needs this one"),
            ("a.swift", "f|a", "(", "f(|a", "before a letter"),
            ("a.swift", "(|)", "[", "([|])", "before a closing bracket"),
            ("a.swift", "let a = |", "\"b\"", "let a = \"b\"|", "a string"),
            ("a.swift", "let a = \"b |\"", "'", "let a = \"b '|\"", "in a string"),
            ("a.swift", "don|", "'", "don'|", "after a letter"),
            ("a.swift", "// see |", "\"", "// see \"|", "in a comment"),
            ("a.swift", "f(|)", "<", "f|", "deletes both"),
            ("a.swift", "f(|a)", "<", "f|a)", "not empty"),
            ("a.swift", "a |b c| d", "(", "a (|b c|) d", "wraps"),
            ("a.swift", "a |b| d", "\"", "a \"|b|\" d", "wraps in quotes"),
            ("a.rs", "&|", "'", "&'|", "a lifetime"),
            ("a.txt", "f |", "(\"", "f (\"|", "plain text"),
            ("a.md", "f |", "(\"", "f (\"|", "Markdown")
        ] {
            let ends = text.utf16.enumerated().filter { $0.element == 0x7C }.map(\.offset)
            try open(text.replacingOccurrences(of: "|", with: ""), file: file)
            textView.setSelectedRange(NSRange(location: ends[0], length: ends.count == 2 ? ends[1] - ends[0] - 1 : 0))
            for key in keys { if key == "<" { textView.deleteBackward(nil) } else { type(String(key)) } }
            let selection = textView.selectedRange(), shown = NSMutableString(string: textView.string)
            if selection.length > 0 { shown.insert("|", at: NSMaxRange(selection)) }
            shown.insert("|", at: selection.location)
            XCTAssertEqual(shown as String, expected, "\(why), \(file)")
            XCTAssertEqual(document.content, textView.string, why)
        }
    }

    func testPairsAtEveryCaretAreOneStep() throws {
        try open("a\nb\n", file: "a.swift")
        textView.setBurinSelectedRanges([NSRange(location: 1, length: 0), NSRange(location: 3, length: 0)])
        type("(")
        XCTAssertEqual(textView.string, "a()\nb()\n")
        textView.undo(nil)
        XCTAssertEqual(textView.string, "a\nb\n")
        textView.redo(nil)
        textView.setBurinSelectedRanges([NSRange(location: 2, length: 0), NSRange(location: 6, length: 0)])
        textView.deleteBackward(nil)
        XCTAssertEqual(textView.string, "a\nb\n")
        XCTAssertEqual(carets, [1, 3])
    }

    func testPairsCanBeTurnedOff() throws {
        let key = "burin_autoCloseBrackets"
        let old = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(old, forKey: key) }
        UserDefaults.standard.set(false, forKey: key)
        try open("f", file: "a.swift")
        textView.setSelectedRange(NSRange(location: 1, length: 0))
        type("(")
        XCTAssertEqual(textView.string, "f(")
    }

    /// What works at one place only goes back to one caret first.
    func testOtherCommandsChangeOnlyThePlaceThatStaysInUse() throws {
        for (name, command, expected) in [
            ("delete a word", { self.textView.doCommand(by: #selector(NSResponder.deleteWordBackward(_:))) }, " a\none b\nc\n"),
            ("move a line", { self.perform(.moveLineDown) }, "one b\none a\nc\n"),
            ("duplicate a line", { self.perform(.duplicateLine) }, "one a\none a\none b\nc\n")
        ] as [(String, () -> Void, String)] {
            for length in [0, 3] {
                try open("one a\none b\nc\n")
                textView.setBurinSelectedRanges([0, 6].map { NSRange(location: $0 + 3 - length, length: length) })
                XCTAssertEqual(carets.count, 2)
                command()
                XCTAssertEqual(textView.string, expected, name)
                XCTAssertEqual(carets.count, 1, name)
                XCTAssertTrue(textView.extraCarets.isEmpty, name)
            }
        }
    }

    /// A suggestion would be accepted at one caret only.
    func testNothingIsSuggestedAtSeveralCarets() throws {
        let key = "enableGhostText"
        let old = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(true, forKey: key)
        defer { UserDefaults.standard.set(old, forKey: key) }
        try open("one\ntwo\n")
        let coordinator = try XCTUnwrap(textView.editorCoordinator)
        coordinator.enableGhostText = true
        textView.setSelectedRange(NSRange(location: 3, length: 0))
        type("a")
        XCTAssertEqual(coordinator.ghostTextDebounceTimer?.isValid, true)
        textView.setBurinSelectedRanges([NSRange(location: 4, length: 0), NSRange(location: 8, length: 0)])
        type("b")
        XCTAssertEqual(textView.string, "oneab\ntwob\n")
        XCTAssertNotEqual(coordinator.ghostTextDebounceTimer?.isValid, true)
        coordinator.autocompletePopup.cancelInFlightRequest()
        coordinator.requestCompletions()
        XCTAssertFalse(coordinator.autocompletePopup.isVisible)
    }

    func testAnInputMethodComposesInOnePlace() throws {
        for selections in [[NSRange(location: 0, length: 3), NSRange(location: 4, length: 3)], [NSRange(location: 3, length: 0), NSRange(location: 7, length: 0)]] {
            try open("one\ntwo\n")
            textView.setBurinSelectedRanges(selections)
            let whole = NSRange(location: NSNotFound, length: 0)
            textView.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: whole)
            textView.insertText("日", replacementRange: whole)
            XCTAssertEqual(textView.string, selections[0].length > 0 ? "日\ntwo\n" : "one日\ntwo\n")
            XCTAssertEqual(carets.count, 1)
        }
    }

    func testAnOutsideChangeMovesEveryCaret() throws {
        try open("one\ntwo\n")
        textView.setBurinSelectedRanges([NSRange(location: 1, length: 0), NSRange(location: 5, length: 0)])
        document.change(to: "new\none\nnew\ntwo\n", basedOn: document.content)
        XCTAssertEqual(carets, [5, 13])
        type("xy")
        XCTAssertEqual(textView.string, "new\noxyne\nnew\ntxywo\n")
    }

    func testTheExtraCaretsAreWhereTheirTextIs() throws {
        try open((0..<40).map { "line \($0) with enough words to need a second row" }.joined(separator: "\n"))
        let places = [3, 130, 400]
        textView.setBurinSelectedRanges(places.map { NSRange(location: $0, length: 0) })
        func expectThere(_ message: String) throws {
            XCTAssertEqual(textView.extraCarets.count, 2, message)
            for (caret, place) in zip(textView.extraCarets, places.dropFirst()) {
                let layout = try XCTUnwrap(textView.layoutManager), container = try XCTUnwrap(textView.textContainer)
                let glyph = layout.glyphIndexForCharacter(at: place)
                let letter = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
                XCTAssertEqual(caret.frame.minX, letter.minX + textView.textContainerOrigin.x, accuracy: 1, message)
                XCTAssertEqual(caret.frame.minY, letter.minY + textView.textContainerOrigin.y, accuracy: 1, message)
                XCTAssertEqual(caret.color, textView.insertionPointColor, message)
                XCTAssertEqual(caret.displayMode, .hidden, "the window is not in use")
            }
        }
        try expectThere("at first")
        let first = textView.extraCarets[1].frame
        hosting.rootView.font = .monospacedSystemFont(ofSize: 20, weight: .regular)
        settle()
        XCTAssertNotEqual(textView.extraCarets[1].frame, first)
        try expectThere("larger text")
        window.setContentSize(NSSize(width: 350, height: 400))
        settle()
        try expectThere("a narrow window")
        hosting.rootView.textColor = .systemRed
        settle()
        XCTAssertEqual(textView.insertionPointColor, .systemRed)
        try expectThere("another color")
    }

    // MARK: -

    private var carets: [Int] { textView.burinSelectedRanges.map(\.location) }

    private func type(_ letters: String) {
        for letter in letters { textView.insertText(String(letter), replacementRange: NSRange(location: NSNotFound, length: 0)) }
    }

    /// A key event for every letter.
    private func press(_ letters: String) throws {
        for letter in letters.map(String.init) {
            textView.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: letter, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: 0
            )))
        }
    }

    private func perform(_ action: KeybindingAction) {
        XCTAssertEqual(textView.editorCoordinator?.perform(action, in: textView), true)
    }

    private func open(_ text: String, file: String = "carets.txt") throws {
        document?.stopWatching()
        window?.close()
        document = DocumentModel(filePath: "/nonexistent/" + file)
        document.change(to: text, basedOn: document.content)
        hosting = NSHostingView(rootView: NativeCodeEditorView(
            text: .constant(text),
            document: document,
            font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            textColor: .labelColor,
            backgroundColor: .textBackgroundColor,
            language: "txt",
            filePath: document.filePath,
            diagnostics: [],
            foldRanges: [],
            foldedLines: [],
            gutterData: GutterData()
        ))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                          styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        textView = try XCTUnwrap(Self.findTextView(in: hosting))
        window.makeFirstResponder(textView)
        settle()
        XCTAssertEqual(textView.string, text)
    }

    private func settle() {
        TestWait.steady("the text's size", turns: 30) { [textView.frame] + textView.extraCarets.map(\.frame) }
    }

    private static func findTextView(in view: NSView) -> NativeEditorTextView? {
        if let match = view as? NativeEditorTextView { return match }
        return view.subviews.lazy.compactMap { findTextView(in: $0) }.first
    }
}
