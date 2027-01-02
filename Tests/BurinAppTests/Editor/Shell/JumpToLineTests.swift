import AcceptanceSupport
import AppKit
import XCTest
@testable import BurinApp

/// A problem, a search result or a link goes to its own file's line, however long
/// that file takes to come on screen, and never moves another file.
@MainActor
final class JumpToLineTests: XCTestCase {
    private var windows: [MountedEditorWindow] = []
    private var window: MountedEditorWindow { windows[0] }

    /// Not from `setUp`, which is `async`: no file would open while it waits.
    private func openWindow() throws {
        let lines = (1...400).map { "line \($0)\n" }.joined()
        windows = [try MountedEditorWindow(files: ["one.txt": lines, "two.txt": lines, "three.txt": lines], opensProject: false)]
        // Until the window is on screen nothing in it listens.
        window.settle(1)
        window.open("one.txt")
        TestWait.until("the first file") { self.editor("one.txt") != nil }
    }

    override func tearDown() async throws {
        for window in windows.reversed() { window.close() }
        windows = []
    }

    func testAProblemInAFileThatIsNotOpenIsShown() throws {
        AccessibilityProbe.enable(for: self)
        try openWindow()
        let path = window.path("two.txt"), problems = DiagnosticsManager.shared
        problems.updateDiagnostics(forFile: path, entries: [DiagnosticEntry(
            filePath: path, line: 299, startCharacter: 0, endCharacter: 4, message: "wrong here", severity: .error, source: nil
        )])
        defer { problems.clearDiagnostics(forFile: path) }
        func press(_ name: String) {
            TestWait.until(name) { !AccessibilityProbe.elements(name, in: self.window.hosting).isEmpty }
            XCTAssertEqual(AccessibilityProbe.elements(name, in: window.hosting).first?.accessibilityPerformPress(), true, name)
        }
        press(L10n.ProblemPanelExt.problemSummary(errors: problems.errorCount, warnings: problems.warningCount))
        defer {
            NotificationCenter.default.post(name: .toggleTerminal, object: nil)
            window.settle(0.1)
        }
        press("wrong here, \(L10n.Diagnostics.lineNumber(300))")
        expectCaret("two.txt", line: 300)
        window.services.selection.path = window.path("one.txt")
        expectCaret("one.txt", line: 1)
    }

    /// The same file again, another file, and one whose editor never came.
    func testOnlyTheNewestJumpCounts() throws {
        try openWindow()
        go("two.txt", 100)
        go("two.txt", 200)
        expectCaret("two.txt", line: 200)

        go("three.txt", 100)
        go("one.txt", 250)
        expectCaret("one.txt", line: 250)
        show("three.txt")
        expectCaret("three.txt", line: 1)
    }

    func testAJumpToAFileThatCannotBeOpenedIsForgotten() throws {
        try openWindow()
        go("later.txt", 300)
        XCTAssertEqual(window.services.selection.path, window.path("one.txt"))
        XCTAssertNil(window.services.documents.all[window.path("later.txt")])
        try (1...400).map { "line \($0)\n" }.joined()
            .write(toFile: window.path("later.txt"), atomically: true, encoding: .utf8)
        show("later.txt")
        expectCaret("later.txt", line: 1)
    }

    func testAJumpToTheOpenEditorTakesEffectAtOnce() throws {
        try openWindow()
        go("one.txt", 300)
        XCTAssertEqual(line(of: editor("one.txt")), 300)
    }

    func testAJumpIsForgottenWhenItsTabIsClosedFirst() throws {
        try openWindow()
        // Sent before the window draws again, so no editor has taken the jump.
        go("two.txt", 300)
        window.services.selection.path = nil
        window.settle(0.2)
        show("two.txt")
        expectCaret("two.txt", line: 1)
    }

    func testAJumpMovesOnlyItsOwnWindow() throws {
        try openWindow()
        let second = try MountedEditorWindow(beside: window, opensProject: false)
        windows.append(second)
        second.settle(1)
        second.open("one.txt")
        TestWait.until("the file in the second window") { self.editor("one.txt", in: second) != nil }

        go("one.txt", 300)
        expectCaret("one.txt", line: 300)
        second.settle(0.2)
        XCTAssertEqual(line(of: editor("one.txt", in: second)), 1)

        second.services.go(to: .init(path: window.path("two.txt"), line: 200))
        expectCaret("two.txt", line: 200, in: second)
        XCTAssertEqual(window.services.selection.path, window.path("one.txt"))
        XCTAssertEqual(line(of: editor("one.txt")), 300)
    }

    /// The other half can show the jump's file too, and have its editor first.
    func testAJumpInASplitMovesOnlyTheHalfInUse() throws {
        try openWindow()
        let split = window.services.selection.splitState
        let first = split.focusedPane
        split.split(direction: .horizontal)
        TestWait.until("both halves") { self.window.textViews.count == 2 }

        // As a click on the other half's minimap does.
        split.focus(first)
        go("one.txt", 200)
        window.settle(0.2)
        XCTAssertEqual(window.textViews.map { line(of: $0) }, [200, 1], "the same file twice, and only one half moves")
        go("one.txt", 1)
        window.settle(0.2)
        split.focus(split.root.allPanes[1])
        window.settle(0.2)

        show("two.txt")
        TestWait.until("the other file beside it") { self.editor("two.txt") != nil && self.editor("one.txt") != nil }
        split.focus(first)

        go("two.txt", 300)
        TestWait.until("the file in both halves") {
            self.window.textViews.count == 2 && self.window.textViews.allSatisfy { $0.editorCoordinator?.filePath == self.window.path("two.txt") }
        }
        window.settle(0.2)
        XCTAssertEqual(window.textViews.map { line(of: $0) }, [300, 1], "the half that showed the file already took the jump")
        XCTAssertEqual(split.focusedPane, first)
    }

    // MARK: -

    private func go(_ name: String, _ line: Int) {
        window.services.go(to: .init(path: window.path(name), line: line))
    }

    private func show(_ name: String) { window.services.selection.path = window.path(name) }

    private func expectCaret(
        _ name: String, line expected: Int, in other: MountedEditorWindow? = nil, file: StaticString = #filePath, at place: UInt = #line
    ) {
        TestWait.until("\(name) on screen") { self.editor(name, in: other) != nil }
        // A jump that should have been forgotten would come now.
        (other ?? window).settle(0.2)
        XCTAssertEqual(line(of: editor(name, in: other)), expected, name, file: file, line: place)
        guard let editor = editor(name, in: other) else { return }
        let row = editor.firstRect(forCharacterRange: editor.selectedRange(), actualRange: nil)
        let seen = editor.window?.convertToScreen(editor.convert(editor.visibleRect, to: nil)) ?? .zero
        XCTAssertTrue(seen.insetBy(dx: -1, dy: -1).contains(NSPoint(x: row.minX, y: row.midY)), "line \(expected) is off screen", file: file, line: place)
    }

    private func line(of editor: NativeEditorTextView?) -> Int? {
        editor.map { $0.lspPosition(at: $0.selectedRange().location).line + 1 }
    }

    private func editor(_ name: String, in other: MountedEditorWindow? = nil) -> NativeEditorTextView? {
        let shown = other ?? window
        shown.hosting.layoutSubtreeIfNeeded()
        return shown.textViews.first { $0.editorCoordinator?.filePath == window.path(name) }
    }
}
