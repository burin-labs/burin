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
        XCTAssertEqual(split.file(for: split.focusedPane), left.filePath)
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

    /// An edit that was asked for before the code changed must not overwrite it.
    func testAnInlineEditNeedsTheCodeItWasMadeFor() {
        let result = InlineEditService.InlineEditResult(
            originalCode: "one", editedCode: "two", filePath: "a.txt", selectionRange: NSRange(location: 2, length: 3)
        )
        XCTAssertEqual(result.applied(to: "a one b"), "a two b")
        XCTAssertNil(result.applied(to: "an one b"))
        XCTAssertNil(result.applied(to: "a on"))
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
        let hosting = NSHostingView(rootView: SplitEditorView(
            splitState: split,
            themeManager: .shared,
            openDocuments: documents,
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
