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

        MenuCommand.perform(.saveFile, keyWindow: left.window)
        window.settle(1)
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
        window.wait { window.services.documents.all.count == 1 }
        XCTAssertEqual(Set(window.services.documents.all.keys), [window.path("b.txt")])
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
        window = try MountedEditorWindow(files: ["a.txt": "a\n", "b.txt": "b\n"])
        window.settle(1)
        window.open("a.txt")
        NotificationCenter.default.post(name: .splitEditorRight, object: nil)
        XCTAssertTrue(window.wait { window.textViews.count == 2 }, "no split")
        window.open("b.txt")
        XCTAssertTrue(window.wait { window.textViews.map(\.string) == ["a\n", "b\n"] }, "\(window.textViews.map(\.string))")
    }

    /// As a click does.
    private func focusLeftHalf() throws -> NativeEditorTextView {
        let left = try XCTUnwrap(window.textViews.first)
        XCTAssertEqual(left.window?.makeFirstResponder(left), true)
        window.settle(0.5)
        // SwiftUI may have made it anew.
        return try XCTUnwrap(window.textViews.first)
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
