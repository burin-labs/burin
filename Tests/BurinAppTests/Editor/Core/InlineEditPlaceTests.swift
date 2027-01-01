import AppKit
import XCTest
@testable import BurinApp

/// An edit by the assistant takes a while. It replaces the code it was made
/// from, and nothing else.
@MainActor
final class InlineEditPlaceTests: XCTestCase {
    private static let text = "one\ntwo\nthree\n"
    private var url: URL!
    private var document: DocumentModel!
    private var service: InlineEditService { .shared }

    override func setUp() async throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("inline-edit-\(UUID().uuidString).swift")
        try Self.text.write(to: url, atomically: true, encoding: .utf8)
        document = DocumentModel(filePath: url.path)
    }

    override func tearDown() async throws {
        service.rejectResult()
        document.stopWatching()
        try? FileManager.default.removeItem(at: url)
    }

    func testAnEditReplacesItsCodeAndUndoBringsItBackInOneStep() {
        let editor = Editor(document)
        offer("zwei\nzweieinhalb", for: "two")
        XCTAssertEqual(accept(), [])
        XCTAssertEqual(document.content, "one\nzwei\nzweieinhalb\nthree\n")
        XCTAssertEqual(editor.view.string, document.content)
        XCTAssertNil(service.pendingResult)

        document.undoManager.undo()
        XCTAssertEqual(document.content, Self.text)
        XCTAssertFalse(document.undoManager.canUndo)
    }

    func testAnEditChangesNothingWhenTextWasTypedAboveItsCode() {
        let editor = Editor(document)
        offer("zwei", for: "two")
        editor.view.setSelectedRange(NSRange(location: 0, length: 0))
        editor.view.insertText("zero ", replacementRange: NSRange(location: NSNotFound, length: 0))
        expectRefused(with: "zero " + Self.text)
    }

    func testAnEditChangesNothingWhenTheFileIsShorterThanItsPlace() {
        let editor = Editor(document)
        offer("drei", for: "three")
        document.change(to: "one\n", basedOn: document.content)
        XCTAssertEqual(editor.view.string, "one\n")
        expectRefused(with: "one\n")
    }

    /// As in two panes or two windows.
    func testAFileInTwoEditorsTakesAnEditOnce() {
        let editors = [Editor(document), Editor(document)]
        offer("two two", for: "two")
        XCTAssertEqual(accept(), [])
        XCTAssertEqual(document.content, "one\ntwo two\nthree\n")
        XCTAssertEqual(editors.map(\.view.string), [document.content, document.content])
        document.undoManager.undo()
        XCTAssertEqual(document.content, Self.text)
    }

    func testAnEditWaitsWhileNoEditorShowsItsFile() {
        offer("zwei", for: "two")
        XCTAssertEqual(accept(), ["Open \(url.lastPathComponent) to accept this edit. Nothing was replaced."])
        XCTAssertNotNil(service.pendingResult)
    }

    private func offer(_ edited: String, for code: String) {
        service.pendingResult = .init(
            originalCode: code, editedCode: edited, filePath: url.path,
            selectionRange: (document.content as NSString).range(of: code)
        )
    }

    /// What the person is told.
    private func accept() -> [String] {
        let before = Set(NotificationManager.shared.notifications.map(\.id))
        service.acceptResult()
        return NotificationManager.shared.notifications.filter { !before.contains($0.id) }.map(\.message)
    }

    private func expectRefused(with text: String, line: UInt = #line) {
        let said = accept()
        XCTAssertEqual(document.content, text, line: line)
        XCTAssertEqual(
            said, ["The code in \(url.lastPathComponent) changed while Burin was working. Nothing was replaced."], line: line
        )
        XCTAssertNotNil(service.pendingResult, "it can still be copied", line: line)
    }

    @MainActor
    private final class Editor {
        let view = NativeEditorTextView(usingTextLayoutManager: false)
        private let coordinator = NativeCodeEditorView.Coordinator(text: .constant(""), gutterData: GutterData())

        init(_ document: DocumentModel) {
            view.isRichText = false
            view.string = document.content
            view.editorCoordinator = coordinator
            view.delegate = coordinator
            coordinator.textView = view
            coordinator.filePath = document.filePath
            coordinator.documentText = document.content
            coordinator.document = document
            coordinator.installNotificationObservers()
        }
    }
}
