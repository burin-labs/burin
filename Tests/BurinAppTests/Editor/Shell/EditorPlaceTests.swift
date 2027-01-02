import AcceptanceSupport
import AppKit
import XCTest
@testable import BurinApp

/// A tab comes back as it was left: selection, scroll position and folds.
@MainActor
final class EditorPlaceTests: XCTestCase {
    private var window: MountedEditorWindow!

    override func tearDown() async throws {
        for document in window?.services.documents.all.values.map({ $0 }) ?? [] { document.discardEdits() }
        window?.close()
        window = nil
    }

    func testATabComesBackAsItWasLeft() throws {
        try openWindow()
        try fold(line: 903)
        try scroll(toLine: 1_206, offset: 5)
        try editor().setBurinSelectedRanges([NSRange(location: 30, length: 4), NSRange(location: 70, length: 3)])
        let left = try seen()
        XCTAssertEqual(left.top, "func name402() {")
        let picture = try picture()

        // Also when the parser is busy and has nothing ready.
        try syntax().longestWait = 0
        try showOther()
        try showLong()
        XCTAssertEqual(try self.picture(), picture, "the same picture at once")
        XCTAssertEqual(try editor().burinSelectedRanges, [NSRange(location: 30, length: 4), NSRange(location: 70, length: 3)])

        // The rest of the file is laid out in parts, and its folds are found again.
        try waitForTheWholeFile()
        XCTAssertEqual(try seen(), left)
        XCTAssertEqual(try self.picture(), picture)
        try scroll(toLine: 1_206, offset: 21)
        XCTAssertNotEqual(try self.picture(), picture, "one line further")
    }

    /// An agent can edit a file whose tab is in the background.
    func testATabComesBackToItsTextAfterTheFileChanged() throws {
        try openWindow()
        try fold(line: 903)
        try fold(line: 1_503)
        try scroll(toLine: 1_206)
        let selected = (try editor().string as NSString).range(of: "name500")
        try editor().setBurinSelectedRanges([selected])
        let left = try seen()
        let picture = try picture()

        try showOther()
        let document = try XCTUnwrap(window.services.documents[window.path("long.swift")])
        let changed = ("// new\n// lines\n" + document.content)
            .replacingOccurrences(of: "func name301() {\n    a()", with: "func name301() {\n    a()\n    b()")
        document.change(to: changed, basedOn: document.content)
        try showLong()

        XCTAssertEqual(try self.picture(), picture, "the same picture at once")
        XCTAssertEqual(try editor().string as NSString, changed as NSString)
        XCTAssertEqual((changed as NSString).substring(with: try editor().selectedRange()), "name500")
        XCTAssertEqual(try editor().editorCoordinator?.cachedHiddenRanges.count, 2)
        try waitForTheWholeFile()
        XCTAssertEqual(try self.picture(), picture)
        XCTAssertEqual(try seen().top, left.top)
        XCTAssertEqual(try seen().hidden, ["    a()\n    b()\n", "    a()\n"])
    }

    /// A split makes both panes' editors anew. After it, each has its own place.
    func testASplitShowsTheSamePlaceTwice() throws {
        try openWindow()
        try scroll(toLine: 1_206)
        let left = try seen()
        window.services.selection.splitState.split(direction: .horizontal)
        TestWait.until("two editors") { self.editors("long.swift").count == 2 }
        // Before that, `seen` cannot tell which row is at the top.
        for editor in editors("long.swift") { try waitForTheWholeFile(in: editor) }
        for editor in editors("long.swift") { XCTAssertEqual(try seen(in: editor).top, left.top) }

        try scroll(toLine: 300, in: XCTUnwrap(editors("long.swift").last))
        let places = try editors("long.swift").map { try seen(in: $0) }
        XCTAssertNotEqual(places[0], places[1])
        try showOther()
        try showLong()
        TestWait.until("two editors") { self.editors("long.swift").count == 2 }
        for editor in editors("long.swift") { try waitForTheWholeFile(in: editor) }
        XCTAssertEqual(try editors("long.swift").map { try seen(in: $0) }, places)
    }

    /// From a search result, a problem or a link, while the file's tab is in the
    /// background and was left somewhere else. Most of the file has no layout yet.
    func testAJumpToALineWinsOverThePlaceTheTabWasLeftAt() throws {
        try openWindow(blocks: 17_000)
        try fold(line: 903)
        let hidden = 905
        for line in [300, 45_000, hidden] {
            try scroll(toLine: 1_206)
            try showOther()
            try showLong()
            let editor = try editor()
            XCTAssertLessThan(
                try XCTUnwrap(editor.layoutManager).firstUnlaidCharacterIndex(), editor.string.utf16.count,
                "the whole file is laid out already, so this shows nothing"
            )
            XCTAssertEqual(editor.editorCoordinator?.cachedHiddenRanges.count, 1)

            window.services.go(to: .init(path: window.path("long.swift"), line: line))
            TestWait.oneTurn()
            try expectOnScreen(line: line, "at once")
            try waitForTheWholeFile(blocks: 17_000)
            window.settle(0.2)
            try expectOnScreen(line: line, "after the rest is laid out")
            XCTAssertEqual(editor.editorCoordinator?.cachedHiddenRanges.count, line == hidden ? 0 : 1)
            XCTAssertEqual(editor.editorCoordinator?.gutterView?.foldedLines.count, line == hidden ? 0 : 1)
        }
    }

    private func expectOnScreen(line: Int, _ when: String) throws {
        let editor = try editor()
        let layoutManager = try XCTUnwrap(editor.layoutManager)
        let start = try XCTUnwrap(editor.editorCoordinator).currentLineStarts[line - 1]
        XCTAssertEqual(editor.selectedRange(), NSRange(location: start, length: 0), "line \(line) \(when)")
        let row = layoutManager.lineFragmentRect(forGlyphAt: layoutManager.glyphIndexForCharacter(at: start), effectiveRange: nil)
            .offsetBy(dx: 0, dy: editor.textContainerInset.height)
        XCTAssertGreaterThan(row.height, 0, "line \(line) is hidden \(when)")
        let visible = editor.visibleRect
        XCTAssertTrue(visible.minY <= row.minY + 1 && row.maxY <= visible.maxY + 1, "line \(line) at \(row), \(visible) on screen \(when)")
    }

    /// The same block stays folded while an agent and a person edit above it,
    /// and opens when its first line changes.
    func testAFoldOnScreenStaysWithItsBlock() throws {
        try openWindow()
        // One block follows directly after another, so that a fold that stays at
        // its line number hides the wrong one.
        try fold(line: 903)
        try scroll(toLine: 890)
        let editor = try editor(), coordinator = try XCTUnwrap(editor.editorCoordinator)
        let document = try XCTUnwrap(window.services.documents[window.path("long.swift")])
        func foldedBlock() throws -> [String] {
            window.settle(0.5)
            TestWait.until("the folds found") { coordinator.foldRanges.count == 2_000 + (document.content.hasPrefix("func new") ? 1 : 0) }
            XCTAssertEqual(coordinator.foldedLines, coordinator.lastAppliedFoldedLines)
            let text = editor.string as NSString
            return coordinator.cachedHiddenRanges.map {
                text.substring(with: text.lineRange(for: NSRange(location: $0.location - 1, length: 0))) + text.substring(with: $0)
            }
        }
        let block = ["func name301() {\n    a()\n"]
        XCTAssertEqual(try foldedBlock(), block)

        document.change(to: "func new() {\n    a()\n}\n" + document.content, basedOn: document.content)
        XCTAssertEqual(try foldedBlock(), block, "an agent's block above")

        editor.setSelectedRange(NSRange(location: 0, length: 0))
        editor.insertText("func newer", replacementRange: NSRange(location: 0, length: 8))
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).range(of: "func name300").location, length: 0))
        for _ in 0..<3 { editor.insertText("\n", replacementRange: editor.selectedRange()) }
        XCTAssertEqual(try foldedBlock(), block, "three lines typed above")

        document.change(to: document.content.replacingOccurrences(of: "func name301()", with: "func renamed()"), basedOn: document.content)
        XCTAssertEqual(try foldedBlock(), [], "another first line")
        let body = (editor.string as NSString).range(of: "func renamed() {\n").upperBound
        let layoutManager = try XCTUnwrap(editor.layoutManager)
        XCTAssertGreaterThan(
            layoutManager.lineFragmentRect(forGlyphAt: layoutManager.glyphIndexForCharacter(at: body), effectiveRange: nil).height, 0
        )
    }

    func testAFoldWhoseFirstLineChangedIsOpen() {
        let text = "a {\n  b {\n    c\n  }\n}\n"
        let place = EditorPlace(text: text, selections: [], top: nil, folds: [
            .init(range: FoldRange(startLine: 1, endLine: 3, kind: .braces), hidden: NSRange(location: 10, length: 6))
        ])
        for changed in ["a {\n    c\n  }\n}\n", "a {\n  d {\n    c\n  }\n}\n", "a {\n  // b {\n    c\n  }\n}\n"] {
            XCTAssertTrue(place.moved(to: changed).folds.isEmpty, changed)
        }
        XCTAssertEqual(place.moved(to: "a {\n  x\n  b {\n    c\n  }\n}\n").folds.map(\.range.startLine), [2])
    }

    func testAFoldWhoseEdgeChangedIsOpen() {
        let text = "a {\n  b\n  c\n}\nd {\n  e\n}\n"
        let place = EditorPlace(text: text, selections: [], top: nil, folds: [
            .init(range: FoldRange(startLine: 0, endLine: 3, kind: .braces), hidden: NSRange(location: 4, length: 8)),
            .init(range: FoldRange(startLine: 4, endLine: 6, kind: .braces), hidden: NSRange(location: 18, length: 4))
        ])
        let moved = place.moved(to: "a {\n  b\nd {\n  e\n}\n")
        XCTAssertEqual(moved.folds.map(\.range), [FoldRange(startLine: 2, endLine: 4, kind: .braces)])
        XCTAssertEqual(moved.folds.map { (moved.text as NSString).substring(with: $0.hidden) }, ["  e\n"])
    }

    // MARK: -

    /// What a person sees of an editor's place.
    private struct Seen: Equatable {
        var top: String
        var offset: CGFloat
        var hidden: [String]
    }

    /// Every third line begins a block that can be folded.
    private func openWindow(blocks: Int = 2_000) throws {
        let long = (0..<blocks).map { "func name\($0)() {\n    a()\n}\n" }.joined()
        window = try MountedEditorWindow(files: ["long.swift": long, "other.swift": "let other = 1\n"])
        TestWait.until("the project") { self.window.services.conversation.projectRoot == self.window.directory.path }
        try showOther()
        try showLong()
        // Colors may come later when the parser needs longer than an editor waits.
        // A picture to compare with must have them.
        try syntax().longestWait = 30
        try waitForTheWholeFile(blocks: blocks)
    }

    private func syntax() throws -> DocumentSyntax {
        try XCTUnwrap(window.services.documents[window.path("long.swift")]).syntax
    }

    private func showLong() throws { show("long.swift") }
    private func showOther() throws { show("other.swift") }

    private func show(_ name: String) {
        NotificationCenter.default.post(name: .openFileInEditor, object: nil, userInfo: ["filePath": window.path(name)])
        TestWait.until(name) { !self.editors(name).isEmpty }
        // The first layout comes one turn after the view.
        TestWait.until("its text on screen") { self.editors(name).allSatisfy { ($0.enclosingScrollView?.documentView?.frame.height ?? 0) > 0 } }
        TestWait.oneTurn()
    }

    private func waitForTheWholeFile(blocks: Int = 2_000, in other: NativeEditorTextView? = nil) throws {
        let editor = try other ?? editor()
        let view = try XCTUnwrap(editor.editorCoordinator?.documentView)
        TestWait.until("the whole file laid out") {
            !view.isFillingLayout && editor.layoutManager?.firstUnlaidCharacterIndex() == editor.textStorage?.length
        }
        TestWait.until("the folds found") { editor.editorCoordinator?.foldRanges.count == blocks }
    }

    private func editor() throws -> NativeEditorTextView { try XCTUnwrap(editors("long.swift").first) }

    private func editors(_ name: String) -> [NativeEditorTextView] {
        func search(_ view: NSView) -> [NativeEditorTextView] {
            [view as? NativeEditorTextView].compactMap { $0 } + view.subviews.flatMap(search)
        }
        window.hosting.layoutSubtreeIfNeeded()
        return search(window.hosting).filter { $0.editorCoordinator?.filePath == window.path(name) }
    }

    private func fold(line: Int) throws {
        let editor = try editor()
        editor.editorCoordinator?.gutterView?.onFoldToggle?(line)
        TestWait.until("the fold") { editor.editorCoordinator?.lastAppliedFoldedLines.contains(line) == true }
        window.settle(0.2)
    }

    private func scroll(toLine line: Int, offset: CGFloat = 0, in other: NativeEditorTextView? = nil) throws {
        let editor = try other ?? editor()
        let layoutManager = try XCTUnwrap(editor.layoutManager)
        let clipView = try XCTUnwrap(editor.enclosingScrollView?.contentView)
        let character = try XCTUnwrap(editor.editorCoordinator).currentLineStarts[line]
        let row = layoutManager.lineFragmentRect(forGlyphAt: layoutManager.glyphIndexForCharacter(at: character), effectiveRange: nil)
        clipView.scroll(to: NSPoint(x: 0, y: row.minY + editor.textContainerInset.height + offset))
        editor.enclosingScrollView?.reflectScrolledClipView(clipView)
        window.settle(0.2)
    }

    /// What the editor draws. Until the whole file is laid out TextKit cannot
    /// say which row is at the top: it finds none beyond the first gap.
    private func picture() throws -> Data {
        let editor = try editor()
        let image = try XCTUnwrap(editor.bitmapImageRepForCachingDisplay(in: editor.visibleRect))
        editor.cacheDisplay(in: editor.visibleRect, to: image)
        return Data(bytes: try XCTUnwrap(image.bitmapData), count: image.bytesPerRow * image.pixelsHigh)
    }

    private func seen(in other: NativeEditorTextView? = nil) throws -> Seen {
        let editor = try other ?? editor()
        let layoutManager = try XCTUnwrap(editor.layoutManager)
        let text = editor.string as NSString
        let container = try XCTUnwrap(editor.textContainer)
        let clipView = try XCTUnwrap(editor.enclosingScrollView?.contentView)
        let top = clipView.bounds.minY - editor.textContainerInset.height
        let glyph = layoutManager.glyphIndex(for: NSPoint(x: 0, y: top), in: container)
        let row = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let line = text.lineRange(for: NSRange(location: layoutManager.characterIndexForGlyph(at: glyph), length: 0))
        return Seen(
            top: text.substring(with: line).trimmingCharacters(in: .newlines),
            offset: (top - row.minY).rounded(),
            hidden: try XCTUnwrap(editor.editorCoordinator).cachedHiddenRanges.map { text.substring(with: $0) }
        )
    }
}
