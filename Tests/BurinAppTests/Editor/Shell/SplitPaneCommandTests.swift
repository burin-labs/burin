import AcceptanceSupport
import BurinCore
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
    /// Of a stand-in for the model.
    private var asked: [InlineEditService.Request] = []
    private var modelAnswer = ""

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

    func testCodeTakesOnTheLineBreaksOfTheFile() throws {
        right.change(to: "a\r\nb\r\n", basedOn: right.content)
        let editor = try XCTUnwrap(editors.first { $0.editorCoordinator?.filePath == right.filePath })
        TestWait.until("the new text on screen") { editor.string == right.content }
        editor.setSelectedRange(NSRange(location: 3, length: 1))
        XCTAssertTrue(destination.replaceSelection(with: "x\ny"))
        XCTAssertEqual(Array(right.content.utf8), Array("a\r\nx\r\ny\r\n".utf8))
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertTrue(destination.insert("1\n2\r\n"))
        XCTAssertEqual(Array(right.content.utf8), Array("1\r\n2\r\na\r\nx\r\ny\r\n".utf8))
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
        let pane = split.focusedPane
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

    /// Return asks the model and then accepts its answer, all from the one field.
    func testAnInlineEditIsAskedForAndAcceptedWithTheKeyboard() throws {
        try close()
        try show(sameFile: true)
        func fields(in view: NSView? = nil) -> [NSTextField] {
            guard let view = view ?? window.contentView else { return [] }
            view.layoutSubtreeIfNeeded()
            return [view as? CommandPaletteNSTextField].compactMap { $0 } + view.subviews.flatMap { fields(in: $0) }
        }
        func press(_ key: Selector) { window.firstResponder?.doCommand(by: key) }
        func answer() -> InlineEditService.State? { inlineEdits.state(in: split.focusedPane, of: left) }
        func startEdit(of editor: NativeEditorTextView, wish: String) throws {
            XCTAssertTrue(window.makeFirstResponder(editor))
            editor.setSelectedRange(NSRange(location: 0, length: 8))
            NotificationCenter.default.post(name: .inlineAIEdit, object: nil)
            TestWait.until("one field, with the keyboard", limit: 10, lastSeen: "\(fields())") {
                let fields = fields()
                return fields.count == 1 && fields[0].currentEditor() != nil
            }
            let half = try XCTUnwrap(editor.enclosingScrollView)
            let field = try XCTUnwrap(fields().first)
            XCTAssertTrue(half.convert(half.bounds, to: nil).contains(field.convert(NSPoint.zero, to: nil)), "the field is in the other half")
            field.currentEditor()?.insertText(wish)
        }
        func ask(_ text: String) {
            modelAnswer = text
            press(#selector(NSResponder.insertNewline(_:)))
            TestWait.until("the answer", limit: 10, lastSeen: "\(String(describing: answer()))") {
                if case .ready = answer() { return true }
                return false
            }
            XCTAssertEqual(left.content, "original\n", "nothing changes before it is accepted")
            XCTAssertNotNil(fields().first?.currentEditor(), "the answer took the keyboard")
        }

        for editor in editors { try startEdit(of: editor, wish: "left alone") }
        XCTAssertEqual(asked, [])
        press(#selector(NSResponder.cancelOperation(_:)))

        try startEdit(of: editors[0], wish: "longer")
        ask("first answer")
        // Another wish is another question, not a yes.
        fields().first?.currentEditor()?.insertText(" please")
        ask("second answer")
        let range = NSRange(location: 0, length: 8)
        XCTAssertEqual(asked, ["longer", "longer please"].map { .init(instruction: $0, code: "original", range: range) })

        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(left.content, "second answer\n")
        TestWait.until("the field gone", limit: 10) { fields().isEmpty }
        XCTAssertTrue(window.firstResponder === editors[0])
        editors[0].undo(nil)
        XCTAssertEqual(left.content, "original\n")

        try startEdit(of: editors[1], wish: "shorter")
        ask("dropped")
        press(#selector(NSResponder.cancelOperation(_:)))
        XCTAssertNil(answer())
        XCTAssertEqual(left.content, "original\n")
        XCTAssertTrue(window.firstResponder === editors[1])
        XCTAssertEqual(editors[1].selectedRange(), range)
    }

    /// Two requests at once end in any order. Each shows up only where it was
    /// asked for, and a second one in the same place replaces the first.
    func testInlineEditsKeepApart() async throws {
        var answers: [String: CheckedContinuation<String, Error>] = [:]
        let edits = InlineEditService(documents: documents, split: split) { request, _ in
            try await withCheckedThrowingContinuation { answers[request.instruction] = $0 }
        }
        let panes = split.root.allPanes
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

    private struct Answer {
        let what, code, answer, edited: String

        init(_ what: String, _ code: String, _ answer: String, _ edited: String) {
            (self.what, self.code, self.answer, self.edited) = (what, code, answer, edited)
        }
    }

    /// People select complete lines, indentation and last line break included.
    func testAnAnswerFitsTheLinesItReplaces() async throws {
        let cases: [Answer] = [
            .init("trimmed by the model", "    a()\n    b()\n", "x()\n    y()", "    x()\n    y()\n"),
            .init("moved left", "    a()\n    b()\n", "x()\ny()", "    x()\n    y()\n"),
            .init("a block moved left", "    a()\n", "if x {\n    y()\n\n}", "    if x {\n        y()\n\n    }\n"),
            .init("a YAML list", "    a: 1\n", "items:\n    - a\n    - b", "    items:\n    - a\n    - b\n"),
            .init("two cases in a row", "    a()\n", "case 1:\n    case 2:\n        y()", "    case 1:\n    case 2:\n        y()\n"),
            .init("only the first line of a switch moved", "    a()\n", "switch x {\n    case 1:\n        y()\n    }", "    switch x {\n    case 1:\n        y()\n    }\n"),
            .init("tabs moved left", "\ta()\n\tb()\n", "if x {\n\ty()\n}", "\tif x {\n\t\ty()\n\t}\n"),
            .init("moved part of the way", "    a()\n    b()\n", "  x()\n  y()", "    x()\n    y()\n"),
            .init("text at the left edge", "    a(\"\"\"\ntext\n    \"\"\")\n", "x(\"\"\"\ntext\n    \"\"\")", "    x(\"\"\"\ntext\n    \"\"\")\n"),
            .init("fenced", "    a()\n    b()\n", "```swift\n    x()\n    y()\n```", "    x()\n    y()\n"),
            .init("fenced, and the fence closed late", "\ta()\n", "```\n\n\tx()\n\n```\n", "\tx()\n"),
            .init("indented further", "  a()\n", "    x()\n", "    x()\n"),
            .init("blank lines around", "\n  a()\n\n", "x()", "\n  x()\n\n"),
            .init("within a line", "a()", "x()\n", "x()"),
            .init("only white space chosen", "  \n", "x()", "  x()\n"),
            .init("fences that are the code", "```\na\n```\n", "```\nx\n```", "```\nx\n```\n"),
            .init("Windows line breaks", "  a()\r\n  b()\r\n", "x()\n  y()", "  x()\r\n  y()\r\n"),
            .init("a part of a line in such a file", "a()", "x()\ny()", "x()\r\ny()")
        ]
        try await check(cases, in: right)
    }

    /// Only there does a colon say that the next line must be indented further.
    func testAPythonBlockThatMovedLeftIsIndentedAgain() async throws {
        try await check([
            .init("moved left", "    a()\n", "if x:\n    y()", "    if x:\n        y()\n"),
            .init("only the first line moved", "    a()\n", "if x:\n        y()", "    if x:\n        y()\n"),
            .init("a comment", "    a()\n", "# Steps:\n    y()", "    # Steps:\n    y()\n"),
            .init("a dictionary", "    \"a\": 1,\n", "\"a\":\n    1,", "    \"a\":\n    1,\n")
        ], in: document("script.py"))
    }

    private func check(_ cases: [Answer], in document: DocumentModel) async throws {
        let pane = split.focusedPane
        for item in cases {
            let (code, edited) = (item.code, item.edited)
            let isWindowsFile = edited.contains("\r\n")
            let above = isWindowsFile ? "above\r\n" : "above\n", below = "below"
            document.change(to: above + code + below, basedOn: document.content)
            let edits = InlineEditService(documents: documents, split: split) { _, _ in item.answer }
            let range = NSRange(location: above.utf16.count, length: code.utf16.count)
            edits.request(.init(instruction: "", code: code, range: range), in: pane, of: document)
            await TestWait.until("the end of the request") { edits.state(in: pane, of: document) != .writing }
            guard case .ready(let result) = edits.state(in: pane, of: document) else { XCTFail(item.what); continue }
            edits.accept(result, in: pane, of: document)
            XCTAssertEqual(Array(document.content.utf8), Array((above + edited + below).utf8), "\(item.what): \(document.content.debugDescription)")
        }
    }

    /// A model that nobody is waiting for costs money.
    func testARequestEndsWithItsPaneItsFileAndItsWindow() async throws {
        var stopped = 0
        func writer(_ request: InlineEditService.Request, _ path: String) async throws -> String {
            do { try await Task.sleep(for: .seconds(600)) } catch { stopped += 1 }
            return "late"
        }
        let edits = InlineEditService(documents: documents, split: split, write: writer)
        let panes = split.root.allPanes
        let request = InlineEditService.Request(instruction: "", code: "original", range: NSRange(location: 0, length: 8))
        edits.request(request, in: panes[0], of: left)
        edits.request(request, in: panes[1], of: right)
        edits.request(request, in: panes[1], of: left)
        OpenDocuments.rename(left.filePath, to: left.filePath + ".moved")
        await TestWait.until("the change of the rename", { documents["\(left.filePath).moved"] != nil })

        split.closePane(panes[0])
        await TestWait.until("the closed pane's request stopped") { stopped == 1 }
        XCTAssertEqual(edits.state(in: panes[1], of: left), .writing, "renaming a file keeps its request")
        documents.close(right.filePath)
        await TestWait.until("the closed file's request stopped") { stopped == 2 }
        XCTAssertEqual(edits.state(in: panes[1], of: left), .writing)
        // App-wide handlers can keep a closed window's objects.
        documents.isInWindow = false
        await TestWait.until("the closed window's request stopped") { stopped == 3 }
    }

    /// Shown as an edit, an empty answer would delete the code.
    func testWithoutAnAnswerThereIsNoEdit() async {
        let pane = split.focusedPane
        let request = InlineEditService.Request(instruction: "", code: "original", range: NSRange(location: 0, length: 8))
        let noCode = "The model returned no code for left.txt. Nothing was changed."
        let cases: [(answer: Result<String, any Error>, said: [String])] = [
            (.success(""), [noCode]), (.success(" \n```\n\n```\n"), [noCode]),
            (.failure(CocoaError(.fileNoSuchFile)), ["Burin could not edit left.txt. Nothing was changed."]),
            (.failure(HarnVMError.trustTakenAway), ["Burin stopped this edit because the folder is no longer trusted."]),
            (.failure(HarnVMError.cancelled), []), (.failure(CancellationError()), [])
        ]
        for (answer, said) in cases {
            NotificationManager.shared.notifications.removeAll()
            let edits = InlineEditService(documents: documents, split: split) { _, _ in try answer.get() }
            edits.request(request, in: pane, of: left)
            XCTAssertEqual(edits.state(in: pane, of: left), .writing)
            await TestWait.until("the end of the request") { edits.state(in: pane, of: left) != .writing }
            XCTAssertNil(edits.state(in: pane, of: left))
            XCTAssertEqual(NotificationManager.shared.notifications.map(\.message), said)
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
        asked = []
        inlineEdits = InlineEditService(documents: documents, split: split) { [weak self] request, _ in
            self?.asked.append(request)
            return self?.modelAnswer ?? ""
        }
        let hosting = NSHostingView(rootView: SplitEditorView(
            splitState: split,
            themeManager: .shared,
            openDocuments: documents,
            inlineEdits: inlineEdits,
            activeFilePath: right.filePath,
            selection: SelectedFile(),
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
