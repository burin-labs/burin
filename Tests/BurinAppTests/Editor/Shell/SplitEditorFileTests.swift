import AcceptanceSupport
import AppKit
import XCTest
@testable import BurinApp

/// The half of a split editor that has the keyboard is the one commands are for.
///
/// Each test has a.txt on the left and b.txt, opened last, on the right.
@MainActor
final class SplitEditorFileTests: XCTestCase {
    private var window: MountedEditorWindow!

    override func tearDown() async throws {
        for document in window?.services.documents.all.values.map({ $0 }) ?? [] { document.discardEdits() }
        window?.close()
        window = nil
    }

    func testSaveWritesTheHalfSomeoneTypesIn() throws {
        try openBoth()
        let left = try focusLeftHalf()
        left.insertText("typed ", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(window.wait { window.services.documents[window.path("a.txt")]?.content == "typed a\n" })

        try save("a.txt", from: left)
        XCTAssertEqual(try String(contentsOfFile: window.path("a.txt"), encoding: .utf8), "typed a\n", "the file typed in")
        XCTAssertEqual(try String(contentsOfFile: window.path("b.txt"), encoding: .utf8), "b\n")
        XCTAssertEqual(window.services.documents[window.path("a.txt")]?.hasUnsavedChanges, false)
    }

    func testTheWindowAndTheAssistantFollowTheHalfInUse() throws {
        try openBoth()
        let left = try focusLeftHalf()
        window.wait { left.window?.title.contains("a.txt") == true }
        XCTAssertEqual(left.window?.title.contains("a.txt"), true, left.window?.title ?? "no window")
        XCTAssertEqual(window.services.selection.path, window.path("a.txt"))
        XCTAssertEqual(window.services.conversation.activeFilePath, window.path("a.txt"))
        XCTAssertEqual(window.textViews.map(\.string), ["a\n", "b\n"], "both halves keep their files")
    }

    func testFindOpensInTheHalfInUseOnly() throws {
        try openBoth()
        let left = try focusLeftHalf()
        XCTAssertEqual(findFields(), [])
        MenuCommand.perform(.findInFile, keyWindow: left.window)
        window.wait { !findFields().isEmpty }
        window.settle(0.5)
        let middle = try XCTUnwrap(window.textViews.last).convert(NSPoint.zero, to: nil).x
        XCTAssertEqual(findFields().map { $0 < middle }, [true])
    }

    func testCloseTabClosesTheFileOfTheHalfInUse() throws {
        try openBoth()
        let left = try focusLeftHalf()
        MenuCommand.perform(.closeTab, keyWindow: left.window)
        window.wait { window.services.documents.all.count == 2 }
        XCTAssertEqual(Set(window.services.documents.all.keys), [window.path("b.txt"), window.path("c.txt")])
    }

    func testSplittingLeavesTheKeyboardInTheNewHalf() throws {
        window = try MountedEditorWindow(files: ["a.txt": "a\n"])
        window.open("a.txt")
        XCTAssertTrue(window.wait { window.textViews.count == 1 })
        try focus(window.textView)
        NotificationCenter.default.post(name: .splitEditorRight, object: nil)
        XCTAssertTrue(window.wait { window.textViews.count == 2 }, "no split")
        XCTAssertTrue(try typingEditor(shows: "a\n") === window.textViews.last, "the keyboard is in the old half")
    }

    func testClosingTheHalfInUseGoesOnWithTheOtherOne() throws {
        try closeHalf(1, leaving: "a.txt", closing: "b.txt")
    }

    func testClosingTheOtherHalfChangesNothingInTheOneInUse() throws {
        try closeHalf(0, leaving: "b.txt", closing: "a.txt")
    }

    /// With the button above that half, the left one being 0. The right one is in use.
    private func closeHalf(_ index: Int, leaving left: String, closing closed: String) throws {
        AccessibilityProbe.enable(for: self)
        try openBoth()
        try focus(window.textViews.last)
        let text = window.textViews[1 - index].string
        let buttons = AccessibilityProbe.elements(L10n.SplitEditor.closePane, in: window.hosting)
            .sorted { $0.accessibilityFrame().minX < $1.accessibilityFrame().minX }
        XCTAssertEqual(buttons.count, 2)
        XCTAssertTrue(buttons[index].accessibilityPerformPress())
        XCTAssertTrue(window.wait { window.textViews.map(\.string) == [text] }, "\(window.textViews.map(\.string))")

        XCTAssertEqual(window.services.selection.path, window.path(left), "the tab shown as selected")
        XCTAssertEqual(window.services.conversation.activeFilePath, window.path(left))
        let editor = try typingEditor(shows: text)
        XCTAssertEqual(editor.window?.title.contains(left), true, editor.window?.title ?? "no window")

        editor.insertText("typed ", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(window.wait { window.services.documents[window.path(left)]?.content == "typed " + text })
        try save(left, from: editor)
        XCTAssertEqual(try String(contentsOfFile: window.path(left), encoding: .utf8), "typed " + text)
        XCTAssertEqual(try String(contentsOfFile: window.path(closed), encoding: .utf8), "\(closed.prefix(1))\n")
    }

    private func save(_ name: String, from editor: NativeEditorTextView, line: UInt = #line) throws {
        let document = try XCTUnwrap(window.services.documents[window.path(name)], line: line)
        XCTAssertTrue(document.hasUnsavedChanges, line: line)
        MenuCommand.perform(.saveFile, keyWindow: editor.window)
        TestWait.until("the save of \(name)", line: line, lastSeen: document.lastError ?? "unsaved") {
            !document.hasUnsavedChanges
        }
    }

    func testMovingBetweenTheHalvesIsNoStepInTheHistory() throws {
        try openBoth()
        for _ in 0..<2 {
            try focus(window.textViews.first)
            XCTAssertEqual(window.services.selection.path, window.path("a.txt"))
            try focus(window.textViews.last)
            XCTAssertEqual(window.services.selection.path, window.path("b.txt"))
        }
        for name in ["a.txt", "c.txt"] {
            NotificationCenter.default.post(name: .navigateBack, object: nil)
            window.settle(0.5)
            XCTAssertEqual(window.services.selection.path, window.path(name))
        }
        // The step back leaves no mark that would swallow the next file.
        window.open("b.txt")
        NotificationCenter.default.post(name: .navigateBack, object: nil)
        window.settle(0.5)
        XCTAssertEqual(window.services.selection.path, window.path("c.txt"))
    }

    /// A half whose file was closed elsewhere must not bring it back.
    func testAHalfWithoutAFileTakesTheSelectedOne() {
        let selection = SelectedFile()
        let split = selection.splitState
        let left = split.focusedPane
        selection.path = "/a.txt"
        split.split(direction: .horizontal)
        selection.path = "/b.txt"
        XCTAssertEqual(split.file(for: left), "/a.txt")
        split.replace("/a.txt", with: nil)
        split.focusedPane = left
        XCTAssertEqual(split.file(for: left), "/b.txt")
        XCTAssertEqual(selection.path, "/b.txt")
    }

    func testBothHalvesFollowARename() {
        let split = EditorSplitState()
        split.selectFile("/Untitled")
        split.split(direction: .horizontal)
        split.replace("/Untitled", with: "/named.txt")
        XCTAssertEqual(split.root.allPanes.map(split.file(for:)), ["/named.txt", "/named.txt"])
    }

    private func openBoth() throws {
        window = try MountedEditorWindow(files: ["a.txt": "a\n", "b.txt": "b\n", "c.txt": "c\n"])
        window.settle(1)
        window.open("c.txt")
        window.open("a.txt")
        NotificationCenter.default.post(name: .splitEditorRight, object: nil)
        XCTAssertTrue(window.wait { window.textViews.count == 2 }, "no split")
        window.open("b.txt")
        XCTAssertTrue(window.wait { window.textViews.map(\.string) == ["a\n", "b\n"] }, "\(window.textViews.map(\.string))")
    }

    private func focusLeftHalf() throws -> NativeEditorTextView { try focus(window.textViews.first) }

    /// As a click does. The keyboard must stay there for what is typed next.
    @discardableResult
    private func focus(_ editor: NativeEditorTextView?) throws -> NativeEditorTextView {
        let editor = try XCTUnwrap(editor)
        XCTAssertEqual(editor.window?.makeFirstResponder(editor), true)
        return try typingEditor(shows: editor.string)
    }

    /// The editor on screen that has the keyboard. SwiftUI may have made it anew.
    private func typingEditor(shows text: String) throws -> NativeEditorTextView {
        window.settle(0.5)
        let typing = window.hosting.window?.firstResponder as? NativeEditorTextView
        XCTAssertEqual(typing?.string, text, "the text of the editor with the keyboard")
        XCTAssertTrue(window.textViews.contains { $0 === typing }, "it is no longer on screen")
        return try XCTUnwrap(typing)
    }

    /// Where each open find bar's text field starts.
    private func findFields() -> [CGFloat] {
        func search(_ view: NSView) -> [NSTextField] {
            [view as? NSTextField].compactMap { $0 } + view.subviews.flatMap(search)
        }
        return search(window.hosting)
            .filter { ($0.placeholderAttributedString?.string ?? $0.placeholderString) == L10n.FindReplace.find }
            .map { $0.convert(NSPoint.zero, to: nil).x }
    }
}
