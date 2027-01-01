import AcceptanceSupport
import SwiftUI
import XCTest
@testable import BurinApp

/// The assistant's "Insert" and "Replace" act on the editor used last in their
/// own window, never on another file that happens to be visible beside it.
@MainActor
final class SplitPaneCommandTests: XCTestCase {
    private var root: URL!
    private var window: NSWindow!
    private var split: EditorSplitState!
    private var destination: CodeDestination!
    private var inlineEdits: InlineEditService!
    private var documents: OpenDocuments!
    private var left: DocumentModel!
    private var right: DocumentModel!

    override func setUp() async throws {
        try show(sameFile: false)
    }

    override func tearDown() async throws {
        try close()
    }

    func testInsertChangesOnlyThePaneInUse() {
        XCTAssertTrue(destination.insert("NEW "))
        XCTAssertEqual(right.content, "NEW original\n")
        XCTAssertEqual(left.content, "original\n")
    }

    /// A new split shows one file twice.
    func testInsertLandsOnceWhenBothPanesShowTheSameFile() throws {
        try close()
        try show(sameFile: true)
        XCTAssertTrue(destination.insert("NEW "))
        TestWait.until("both panes alike") { editors.allSatisfy { $0.string == "NEW original\n" } }
        XCTAssertEqual(left.content, "NEW original\n")
    }

    func testReplaceSelectionChangesOnlyThePaneInUse() {
        for editor in editors { editor.setSelectedRange(NSRange(location: 0, length: 8)) }
        TestWait.until("the button enabled") { destination.canReplace }
        XCTAssertTrue(destination.replaceSelection(with: "changed"))
        XCTAssertEqual(right.content, "changed\n")
        XCTAssertEqual(left.content, "original\n")
    }

    /// Clicking in the other pane's text makes it the one in use, for the
    /// assistant and for the split.
    func testTheEditorClickedLastGetsTheCode() throws {
        let editor = try XCTUnwrap(editors.first { $0.editorCoordinator?.filePath == left.filePath })
        XCTAssertTrue(window.makeFirstResponder(editor))
        TestWait.until("its pane in use") { split.file(for: split.focusedPane) == left.filePath }
        editor.setSelectedRange(NSRange(location: 0, length: 8))
        XCTAssertEqual(destination.selection()?.filePath, left.filePath)
        XCTAssertTrue(destination.insert("NEW "))
        XCTAssertEqual(left.content, "NEW original\n")
        XCTAssertEqual(right.content, "original\n")
    }

    func testWithoutAnEditorThereIsNothingToInsertInto() {
        TestWait.until("the button enabled") { destination.canInsert }
        XCTAssertFalse(destination.canReplace, "nothing is selected")
        XCTAssertFalse(destination.replaceSelection(with: "changed"))
        window.contentView = NSView()
        TestWait.until("the button disabled") { !destination.canInsert }
        XCTAssertFalse(destination.insert("NEW "))
        XCTAssertEqual([left.content, right.content], ["original\n", "original\n"])
    }

    /// The focus can move while SwiftUI updates its views, when nothing may be
    /// published.
    func testFocusChangesTheSplitOnlyAfterTheUpdate() throws {
        let editor = try XCTUnwrap(editors.first { $0.editorCoordinator?.filePath == left.filePath })
        let before = split.focusedPane
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertEqual(split.focusedPane, before)
        TestWait.until("the other pane in use") { split.focusedPane != before }

        // The pane can be gone by then.
        XCTAssertTrue(window.makeFirstResponder(try XCTUnwrap(editors.first { $0 !== editor })))
        let closed = before, kept = split.focusedPane
        split.closePane(closed)
        TestWait.oneTurn()
        XCTAssertEqual(split.focusedPane, kept)
    }

    // MARK: - Inline edits

    func testAnInlineEditFindsItsCode() {
        let result = InlineEditService.Result(originalCode: "one", editedCode: "two", range: NSRange(location: 2, length: 3))
        XCTAssertEqual(result.applied(to: "a one b"), "a two b")
        XCTAssertEqual(result.applied(to: "one one b"), nil, "moved, and there twice")
        XCTAssertEqual(result.applied(to: "line above\na one b"), "line above\na two b", "moved")
        XCTAssertEqual(result.applied(to: "a one one"), "a two one", "still in its place")
        XCTAssertNil(result.applied(to: "a on"))
    }

    /// Accepting is one step of its own, whichever pane undoes it. No caret
    /// leaves its text, except that undoing shows what came back, as always.
    func testOneUndoTakesBackAnAcceptedEdit() throws {
        try close()
        try show(sameFile: true)
        let editors = editors
        editors[0].setSelectedRange(NSRange(location: 0, length: 0))
        editors[0].insertText("typed\n", replacementRange: NSRange(location: 0, length: 0))
        let pane = PaneID()
        func accept() {
            inlineEdits.accept(
                .init(originalCode: "original", editedCode: "a longer text", range: NSRange(location: 6, length: 8)),
                in: pane, of: left
            )
        }
        for (index, undoing) in editors.enumerated() {
            editors[0].setSelectedRange(NSRange(location: 2, length: 0))
            editors[1].setSelectedRange(NSRange(location: 15, length: 0))
            accept()
            XCTAssertEqual(left.content, "typed\na longer text\n")
            XCTAssertEqual(editors.map(\.string), [left.content, left.content])
            XCTAssertEqual(editors.map { $0.selectedRange().location }, [2, 20])
            undoing.undo(nil)
            XCTAssertEqual(left.content, "typed\noriginal\n")
            XCTAssertEqual(editors.map(\.string), [left.content, left.content])
            XCTAssertEqual(editors.map { $0.selectedRange().location }, index == 0 ? [14, 15] : [2, 14])
        }
        editors[1].undo(nil)
        XCTAssertEqual(left.content, "original\n", "the step before it is still there")
    }

    /// Two requests at once end in any order. Each shows up only where it was
    /// asked for, and a second one in the same place replaces the first.
    func testInlineEditsKeepApart() async throws {
        var answers: [String: CheckedContinuation<String, Error>] = [:]
        let edits = InlineEditService { request, _ in
            try await withCheckedThrowingContinuation { answers[request.instruction] = $0 }
        }
        let panes = [PaneID(), PaneID()]
        func ask(_ name: String, _ pane: PaneID, _ document: DocumentModel) async {
            edits.request(.init(instruction: name, code: "original", range: NSRange(location: 0, length: 8)), in: pane, of: document)
            await TestWait.until("the request") { answers[name] != nil }
        }
        func code(_ pane: PaneID, _ document: DocumentModel) -> String? {
            guard case .ready(let result) = edits.state(in: pane, of: document) else { return nil }
            return result.editedCode
        }
        await ask("first", panes[0], left)
        await ask("other pane", panes[1], left)
        await ask("other file", panes[0], right)
        answers["other pane"]?.resume(returning: "B")
        await TestWait.until("its answer") { code(panes[1], left) != nil }
        XCTAssertEqual(edits.state(in: panes[0], of: left), .writing)
        XCTAssertEqual(edits.state(in: panes[0], of: right), .writing)

        await ask("again", panes[0], left)
        answers["first"]?.resume(returning: "too late")
        answers["again"]?.resume(returning: "A")
        await TestWait.until("its answer") { code(panes[0], left) != nil }
        XCTAssertEqual(code(panes[0], left), "A")
        XCTAssertEqual(code(panes[1], left), "B")
        answers["other file"]?.resume(returning: "C")
        await TestWait.until("its answer") { code(panes[0], right) != nil }
    }

    /// Shown as an edit, an empty answer would delete the code.
    func testWithoutAnAnswerThereIsNoEdit() async {
        let pane = PaneID()
        let request = InlineEditService.Request(instruction: "", code: "original", range: NSRange(location: 0, length: 8))
        for error in [nil, CocoaError(.fileNoSuchFile)] {
            NotificationManager.shared.notifications.removeAll()
            let edits = InlineEditService { _, _ in
                if let error { throw error }
                return ""
            }
            edits.request(request, in: pane, of: left)
            XCTAssertEqual(edits.state(in: pane, of: left), .writing)
            await TestWait.until("the end of the request") { edits.state(in: pane, of: left) != .writing }
            XCTAssertNil(edits.state(in: pane, of: left))
            XCTAssertEqual(NotificationManager.shared.notifications.map(\.message), [
                "The assistant wrote no edit for left.txt. Your code is unchanged."
            ])
            XCTAssertEqual(left.content, "original\n")
        }
    }

    /// Two windows on a project can show one file, and each has its own chat.
    func testEachWindowKeepsItsOwnEditor() throws {
        let first = try MountedEditorWindow(files: ["a.txt": "original\n"])
        first.settle(1)
        let second = try MountedEditorWindow(beside: first)
        defer {
            first.services.documents.all.values.forEach { $0.discardEdits() }
            second.close()
            first.close()
        }
        second.settle(1)
        first.open("a.txt")
        TestWait.until("both editors") { first.textView != nil && second.textView != nil }
        second.textView?.setSelectedRange(NSRange(location: 8, length: 0))
        TestWait.until("both ready") { first.services.codeDestination.canInsert && second.services.codeDestination.canInsert }
        XCTAssertTrue(second.services.codeDestination.insert(" NEW"))
        XCTAssertEqual(second.services.documents.all[first.path("a.txt")]?.content, "original NEW\n")
    }

    // MARK: -

    private func show(sameFile: Bool) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("split-panes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        documents = OpenDocuments()
        left = try document("left.txt")
        right = sameFile ? left : try document("right.txt")
        split = EditorSplitState()
        split.selectFile(left.filePath)
        split.split(direction: .horizontal)
        split.selectFile(right.filePath)
        destination = CodeDestination()
        inlineEdits = InlineEditService { _, _ in "" }
        let hosting = NSHostingView(rootView: SplitEditorView(
            splitState: split,
            themeManager: .shared,
            openDocuments: documents,
            inlineEdits: inlineEdits,
            activeFilePath: right.filePath,
            onNavigate: { _, _ in }
        ).environment(\.codeDestination, destination).frame(width: 900, height: 400))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 400),
                          styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        TestWait.until("an editor in both panes") { editors.count == 2 }
    }

    private func close() throws {
        for document in documents.all.values { document.discardEdits() }
        window.contentView = nil
        documents.closeAll()
        try FileManager.default.removeItem(at: root)
    }

    private func document(_ name: String) throws -> DocumentModel {
        let file = root.appendingPathComponent(name)
        try "original\n".write(to: file, atomically: true, encoding: .utf8)
        return try documents.open(file.path)
    }

    private var editors: [NativeEditorTextView] {
        window.contentView?.layoutSubtreeIfNeeded()
        func search(_ view: NSView) -> [NativeEditorTextView] {
            ((view as? NativeEditorTextView).map { [$0] } ?? []) + view.subviews.flatMap(search)
        }
        return window.contentView.map(search) ?? []
    }
}
